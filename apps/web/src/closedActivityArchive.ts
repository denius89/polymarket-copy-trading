const closedSessions = new Set([
  '2d3c94e5-31f0-42fb-a93e-0b822f602cc1',
  'a43fb6ea-3855-4dc2-a43e-dfabad9887f1',
]);
export const isClosedActivitySession = (id:string) => closedSessions.has(id);

export type ArchiveItem = {
  activityId:string; sequence:string; at:string; market:string|null; outcome:string|null;
  side:'BUY'|'SELL'; status:'skipped'|'pending'|'filled'; executionId:string|null;
};
type Cursor = 'latest'|bigint;
type Batch = {items:ArchiveItem[];after:bigint;end:bigint;high:bigint};
export type ArchiveState = {items:ArchiveItem[];earlier:boolean;loadingEarlier:boolean};
const pageSize=50n;
const pageStart=(end:bigint)=>end>pageSize?end-pageSize:0n;
const invalid=()=>new Error('INVALID_ACTIVITY_RESPONSE');
const object=(value:unknown): value is Record<string,unknown>=>typeof value==='object'&&value!==null&&!Array.isArray(value);
const sequence=(value:unknown):value is string=>typeof value==='string'&&/^(?:0|[1-9][0-9]{0,18})$/.test(value)&&BigInt(value)<=9223372036854775807n;
const uuid=(value:unknown):value is string=>typeof value==='string'&&/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(value);
const date=(value:unknown):value is string=>typeof value==='string'&&Number.isFinite(Date.parse(value))&&new Date(value).toISOString()===value;
const label=(value:unknown,max:number):value is string|null=>value===null||(typeof value==='string'&&value.trim().length>0&&[...value].length<=max&&!/\p{Cc}/u.test(value));

export function readArchiveBatch(value:unknown,sessionId:string,cursor:Cursor,limit:bigint,routed=false):Batch {
  if(!(routed?uuid(sessionId):isClosedActivitySession(sessionId))||!object(value)||value.sessionId!==sessionId
    ||(value.schemaVersion!=='live-buy-activity-v1'&&value.schemaVersion!=='paper-source-activity-v3'&&
      !(routed&&value.schemaVersion==='paper-imported-buy-activity-v1'))
    ||!object(value.page)||!Array.isArray(value.items)||value.items.length>50)throw invalid();
  const {page}=value;
  if(!sequence(page.afterSequence)||!sequence(page.nextAfterSequence)||!sequence(page.highWatermark))throw invalid();
  const high=BigInt(page.highWatermark),after=BigInt(page.afterSequence),end=BigInt(page.nextAfterSequence);
  const expected=high-after<limit?high-after:limit;
  if(after!==(cursor==='latest'?pageStart(high):cursor)||expected<0n
    ||end!==after+expected||value.items.length!==Number(expected)||page.hasMore!==(end<high))throw invalid();
  const items=value.items.map((row,index):ArchiveItem=>{
    if(value.schemaVersion==='paper-imported-buy-activity-v1'){
      if(!object(row)||!uuid(row.executionId)||row.sequence!==String(after+BigInt(index)+1n)||!date(row.settledAt))throw invalid();
      return {activityId:row.executionId,executionId:row.executionId,sequence:row.sequence,
        at:row.settledAt,market:null,outcome:null,side:'BUY',status:'filled'};
    }
    if(!object(row)||!uuid(row.activityId)||row.sequence!==String(after+BigInt(index)+1n)
      ||!object(row.source)||row.source.venueCode!=='polymarket'||!date(row.source.sourceOccurredAt)
      ||!object(row.trade)||!label(row.trade.marketTitle,2048)||!label(row.trade.outcome,256)
      ||(row.trade.side!=='BUY'&&row.trade.side!=='SELL')||!object(row.decision)
      ||(row.decision.status!=='skipped'&&row.decision.status!=='pending'&&row.decision.status!=='filled'))throw invalid();
    const filled=row.decision.status==='filled';
    const copy=row.decision.copy;
    if(filled&&(!object(copy)||copy.kind!=='filled'||!uuid(copy.executionId)||!date(copy.settledAt)))throw invalid();
    const settlement=filled?copy as {executionId:string;settledAt:string}:null;
    return {activityId:row.activityId,sequence:row.sequence,at:settlement?.settledAt??row.source.sourceOccurredAt,
      market:row.trade.marketTitle,outcome:row.trade.outcome,side:row.trade.side,status:row.decision.status,
      executionId:settlement?.executionId??null};
  });
  return {items,after,end,high};
}

export function createClosedArchivePager(
  sessionId:string, signal:AbortSignal,
  read:(cursor:string,limit:number)=>Promise<unknown>,
  publish:(state:ArchiveState)=>void, fail:(error:unknown)=>void, routed=false,
) {
  let latest:Batch|null=null;
  let lower=0n;
  let entries=new Map<string,ArchiveItem>();
  let busy=false;
  async function get(cursor:Cursor,count:bigint) {
    const raw=await read(String(cursor),Number(count));
    return signal.aborted?null:readArchiveBatch(raw,sessionId,cursor,count,routed);
  }
  function merged(batch:Batch,current:Map<string,ArchiveItem>) {
    const next=new Map(current);
    const ids=new Map(Array.from(next.values(),item=>[item.activityId,item.sequence]));
    for(const item of batch.items){
      if((next.has(item.sequence)&&next.get(item.sequence)?.activityId!==item.activityId)
        ||(ids.has(item.activityId)&&ids.get(item.activityId)!==item.sequence))throw invalid();
      next.set(item.sequence,item);
      ids.set(item.activityId,item.sequence);
    }
    return next;
  }
  function display(loadingEarlier=false){
    if(!latest||signal.aborted)return;
    publish({items:[...entries.values()].sort((a,b)=>a.sequence===b.sequence?0:BigInt(a.sequence)>BigInt(b.sequence)?-1:1),
      earlier:lower>0n,loadingEarlier});
  }
  async function refresh(){
    if(signal.aborted||busy)return;
    busy=true;
    try{
      const next=await get('latest',pageSize);
      if(!next)return;
      if(latest&&next.high<latest.high)throw invalid();
      const replace=latest===null||next.after>latest.end;
      entries=merged(next,replace?new Map():entries);
      if(replace||next.after<lower)lower=next.after;
      latest=next;
      display();
      fail(null);
    }catch(error){if(!signal.aborted)fail(error);}
    finally{busy=false;}
  }
  async function loadEarlier(){
    if(signal.aborted||busy||!latest||lower===0n)return;
    busy=true;
    display(true);
    try{
      const after=pageStart(lower);
      const older=await get(after,lower-after);
      if(!older)return;
      if(older.end!==lower||older.high<latest.high)throw invalid();
      entries=merged(older,entries);
      lower=after;
      fail(null);
    }catch(error){if(!signal.aborted)fail(error);}
    finally{busy=false;display();}
  }
  return {refresh,loadEarlier};
}
