import {decodeLimitlessBuySnapshot} from '../limitless-buy/snapshot.ts';
import {RpcRefusal} from '../storage/transaction.ts';
import {Temporal} from '@js-temporal/polyfill';
import {exactObject,uuid,positiveVersion} from '../http/input.ts';
import {timestamp,decodeSession,decodeLiveBuyContext} from '../paper/responses.ts';
import {StorageRecordUnavailable} from '../storage/transaction.ts';
import type {PolygonTransaction} from '../storage/transaction.ts';
import type {TrustedUserProof} from '../paper/service.ts';
import {decodeCoreState} from './core-adapter.mjs';
type CoreState = ReturnType<typeof decodeCoreState> & {settlementTotals?:{payout:Amount;costReleased:Amount}};
type Amount = {n:string;d:string};

const bad=():never=>{throw new StorageRecordUnavailable();};
export interface LiveBuySession {
  schemaVersion:'live-buy-session-v1'|'live-buy-session-v3';sessionId:string;sessionVersion:string;
  snapshotId:string;snapshotVersion:string;ledgerSequence:string;asOf:string;ianaTimezone:string;
  financial:CoreState;valuation:{status:'unavailable'};
}
/** Decode only the public pointer and financial core; context/activity extend this closed wire below. */
export function decodeFinancialPointer(value:unknown,expectedId:string|null):LiveBuySession {
  try{
    const v=exactObject(value,['schemaVersion','sessionId','sessionVersion','snapshotId','snapshotVersion','ledgerSequence','asOf','ianaTimezone','financial','valuation']);
    if(!['live-buy-session-v1','live-buy-session-v3'].includes(v.schemaVersion as string)||!uuid(v.sessionId)||(expectedId!==null&&v.sessionId!==expectedId)||!uuid(v.snapshotId)||
      !positiveVersion(v.sessionVersion)||!positiveVersion(v.snapshotVersion)||!positiveVersion(v.ledgerSequence)||!timestamp(v.asOf)||
      typeof v.ianaTimezone!=='string'||v.ianaTimezone.length>128)bad();
    const valuation=exactObject(v.valuation,['status']);if(valuation.status!=='unavailable')bad();
    // Reject unknown timezone; never silently choose host timezone.
    new Intl.DateTimeFormat('en',{timeZone:v.ianaTimezone as string});
    const financial=decodeCoreState(v.financial,v.sessionId as string) as CoreState;
    if((v.schemaVersion==='live-buy-session-v3')!==(financial.schemaVersion==='paper-buy-core-state-v3'))bad();
    if(financial.version!==v.snapshotVersion||financial.snapshotId!==v.snapshotId||v.sessionVersion!==v.snapshotVersion||v.ledgerSequence!==v.snapshotVersion||BigInt(v.snapshotVersion as string)<=1n)bad();
    return {...v,financial,valuation} as unknown as LiveBuySession;
  }catch{throw new StorageRecordUnavailable();}
}

const addQ=(a:{n:string;d:string},b:{n:string;d:string})=>{
  let n=BigInt(a.n)*BigInt(b.d)+BigInt(b.n)*BigInt(a.d),d=BigInt(a.d)*BigInt(b.d),x=n,y=d;
  while(y){const r=x%y;x=y;y=r;}n/=x;d/=x;
  if(String(n).length>256||String(d).length>256)bad();return {n:String(n),d:String(d)};
};
const sameQ=(a:{n:string;d:string},b:{n:string;d:string})=>BigInt(a.n)*BigInt(b.d)===BigInt(b.n)*BigInt(a.d);
const q=(v:unknown)=>{
  const x=exactObject(v,['n','d']);
  if(typeof x.n!=='string'||typeof x.d!=='string'||!/^(0|[1-9][0-9]{0,255})$/.test(x.n)||!/^[1-9][0-9]{0,255}$/.test(x.d))bad();
  let a=BigInt(x.n as string),b=BigInt(x.d as string);while(b){const c=a%b;a=b;b=c;}if(a!==1n)bad();
  return x as {n:string;d:string};
};
function attachPositionLabels(positions:CoreState['positions'], labels:unknown) {
  if(labels===undefined)return positions;
  if(!Array.isArray(labels)||labels.length>positions.length)bad();
  const key=(position:{conditionId:string;tokenId:string})=>JSON.stringify([position.conditionId,position.tokenId]);
  const positionKeys=new Set(positions.map(key));
  const matched=new Map<string,{marketTitle:string;outcome:string}>();
  for(const raw of labels as unknown[]){
    const label=exactObject(raw,['conditionId','tokenId','marketTitle','outcome']);
    if(typeof label.conditionId!=='string'||typeof label.tokenId!=='string'||
      typeof label.marketTitle!=='string'||!label.marketTitle.trim()||label.marketTitle.length>2048||/\p{Cc}/u.test(label.marketTitle)||
      typeof label.outcome!=='string'||!label.outcome.trim()||label.outcome.length>256||/\p{Cc}/u.test(label.outcome))bad();
    const id=key({conditionId:label.conditionId as string,tokenId:label.tokenId as string});
    if(!positionKeys.has(id)||matched.has(id))bad();
    matched.set(id,{marketTitle:label.marketTitle as string,outcome:label.outcome as string});
  }
  return positions.map(position=>{
    const label=matched.get(key(position));
    return label?{...position,...label}:position;
  });
}

export function decodeBuySessionReply(value:unknown,expectedId:string|null):Record<string,any>|null {
  try{
    if(value&&typeof value==='object'&&Object.hasOwn(value,'buyState')){
      const v=exactObject(value,['http','schemaVersion','sessionId','buyState']);
      if(v.http!==200||v.schemaVersion!=='live-buy-session-v1'||v.buyState!==null||
        (v.sessionId!==null&&!uuid(v.sessionId))||(expectedId!==null&&v.sessionId!==expectedId))bad();
      return null;
    }
    const keys=['http','schemaVersion','sessionId','sessionVersion','snapshotId','snapshotVersion','ledgerSequence','asOf','ianaTimezone','financial','valuation','context','dailyContext'];
    if(value&&typeof value==='object'&&Object.hasOwn(value,'positionLabels'))keys.push('positionLabels');
    const v=exactObject(value,keys);
    if(v.http!==200)bad();
    const {http,context,dailyContext,positionLabels,...pointer}=v;
    const financial=decodeFinancialPointer(pointer,expectedId);
    const c=decodeLiveBuyContext(context,financial.sessionId),summary=c.summary;
    if(summary.updatedAt!==financial.asOf)bad();
    for(const k of ['sessionId','sessionVersion','snapshotVersion','asOf','ianaTimezone'])if(summary[k]!==v[k])bad();
    const day=exactObject(dailyContext,['day','timezone','used','reserved','limit','nextResetAt','asOf']);
    if(typeof day.day!=='string'||!/^\d{4}-\d{2}-\d{2}$/.test(day.day)||!Number.isFinite(Date.parse(day.day+'T00:00:00.000Z'))||
      new Date(day.day+'T00:00:00.000Z').toISOString().slice(0,10)!==day.day||day.timezone!==financial.ianaTimezone||
      !timestamp(day.asOf)||!timestamp(day.nextResetAt)||Date.parse(day.nextResetAt as string)<=Date.parse(day.asOf as string)||
      Date.parse(day.asOf as string)<Date.parse(financial.asOf))bad();
    q(day.used);q(day.reserved);const limit=q(day.limit);if(limit.n==='0'||limit.n!==c.settings.effectiveDailyBuyLimit.n||limit.d!==c.settings.effectiveDailyBuyLimit.d)bad();
    const parts=new Intl.DateTimeFormat('en-US',{timeZone:financial.ianaTimezone,year:'numeric',month:'2-digit',day:'2-digit'}).formatToParts(new Date(day.asOf as string));
    const part=(type:string)=>parts.find(p=>p.type===type)?.value;
    if(day.day!==`${part('year')}-${part('month')}-${part('day')}`)bad();
    const nextMidnight=Temporal.Instant.from(day.asOf as string).toZonedDateTimeISO(financial.ianaTimezone).toPlainDate().add({days:1}).toZonedDateTime(financial.ianaTimezone).toInstant().toString({smallestUnit:'millisecond'});
    if(day.nextResetAt!==nextMidnight)bad();
    const cost=financial.financial.positions.reduce(
      (total:{n:string;d:string},p:{cost:{n:string;d:string}})=>addQ(total,p.cost),{n:'0',d:'1'});
    const totals=financial.financial.settlementTotals;
    const accounted=addQ(addQ(financial.financial.cash,cost),financial.financial.cashExpenses);
    if(totals ? !sameQ(addQ(accounted,totals.costReleased),addQ(c.settings.budget,totals.payout))
              : !sameQ(accounted,c.settings.budget))bad();
    const positions=attachPositionLabels(financial.financial.positions,positionLabels);
    return {...financial,financial:{...financial.financial,positions},context:c,dailyContext:day};
  }catch{throw new StorageRecordUnavailable();}
}
export async function readCurrentFinancial(tx:PolygonTransaction,auth:TrustedUserProof,sessionId:string|null):Promise<Record<string,any>>{
  const raw=await tx.call('buy_session_read_v1',{auth,session_id:sessionId});
  const bound=decodeBuySessionReply(raw,sessionId);
  if(bound)return {session:bound};
  // Explicit unbound only. Missing/malformed or unavailable RPC never becomes EMPTY.
  const actualId=raw.sessionId as string|null;
  const q04=decodeSession(await tx.call('q04_session',{auth,session_id:actualId}),sessionId??actualId);
  return readLimitlessFinancial(tx,auth,q04);
}

async function readLimitlessFinancial(tx:PolygonTransaction,auth:TrustedUserProof,q04:Record<string,any>):Promise<Record<string,any>> {
  const summary=q04.session?.summary;
  if(summary?.dataOrigin!=='public_api')return q04;
  const sid=summary.sessionId as string;
  try {
    // Candidate-only rollout: absent/`v1` retains the deployed read; never retry another RPC on failure.
    const configured=process.env.POLYGON_LIMITLESS_BUY_READ_VERSION;
    if(configured!==undefined&&configured!=='v1'&&configured!=='v2')throw new StorageRecordUnavailable();
    const rpc=configured==='v2'?'limitless_buy_read_v2':'limitless_buy_read_v1';
    const rawSnapshot=await tx.call(rpc,{auth,session_id:sid});
    const snapshot=decodeLimitlessBuySnapshot(rawSnapshot,sid);
    if(!snapshot)throw new StorageRecordUnavailable();
    const budget=q04.session.settings.budget;
    if(BigInt(snapshot.balance.openingMicros)*BigInt(budget.d)!==BigInt(budget.n)*1_000_000n)
      throw new StorageRecordUnavailable();
    return {...q04,limitlessBuy:snapshot};
  } catch(error) {
    // Q04 has already proved ownership, visibility, identity and the empty base snapshot.
    // The linked writer returns 404 until the operator binds this exact demo session.
    if(error instanceof RpcRefusal&&error.response.http===404&&error.response.reason==='RESOURCE_NOT_FOUND')
      return {...q04,limitlessBuy:null};
    throw error;
  }
}
