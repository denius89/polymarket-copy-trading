import type {MoneyValue,PaperActivityItem} from './api';

const pairSessions = new Set([
  '2d3c94e5-31f0-42fb-a93e-0b822f602cc1',
  'a43fb6ea-3855-4dc2-a43e-dfabad9887f1',
]);

export const isClosedPairSession = (sessionId: string): boolean => pairSessions.has(sessionId);

export interface ClosedPairPurchase {
  kind:'virtual_purchase';
  venue:'polymarket';
  executionId:string;
  settledAt:string;
  snapshotId:string;
  snapshotVersion:string;
  conditionId:string;
  tokenId:string;
  marketTitle:string|null;
  outcome:string|null;
  quantity:MoneyValue;
  notional:MoneyValue;
  cashFee:MoneyValue;
  quantityFee:MoneyValue;
  cashDebited:MoneyValue;
  unit:'virtual_USD';
}

export interface ClosedPairAccount {
  snapshotId:string;
  snapshotVersion:string;
  cash:MoneyValue;
  available:MoneyValue;
  reserved:MoneyValue;
  cashExpenses?:MoneyValue;
  positions:{conditionId:string;tokenId:string;quantity:MoneyValue;cost?:MoneyValue;reserved?:MoneyValue;
    marketTitle?:string|null;outcome?:string|null}[];
}

export interface ClosedPairActivity {
  account:ClosedPairAccount;
  recentConfirmed:ClosedPairPurchase[];
}

export interface ClosedPairAccountRead {
  sessionId:string;
  loginId:string;
  snapshot:ClosedPairActivity|null;
  authRequired?:boolean;
}

export function closedPairAccountView(read:ClosedPairAccountRead|undefined,sessionId:string,loginId:string|null) {
  return loginId&&read?.sessionId===sessionId&&read.loginId===loginId?read:undefined;
}

function exact(value: unknown, keys: readonly string[]): value is Record<string,unknown> {
  return typeof value==='object'&&value!==null&&!Array.isArray(value)
    && Object.keys(value).length===keys.length&&keys.every(key=>Object.hasOwn(value,key));
}

const uuid=(value:unknown):value is string=>typeof value==='string'
  && /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/.test(value);
const money=(value:unknown):value is MoneyValue=>exact(value,['n','d'])
  && typeof value.n==='string'&&/^(?:0|[1-9][0-9]{0,255})$/.test(value.n)
  && typeof value.d==='string'&&/^[1-9][0-9]{0,255}$/.test(value.d);
const label=(value:unknown,max:number):boolean=>typeof value==='string'
  && value.trim().length>0&&[...value].length<=max&&!/\p{Cc}/u.test(value);

function version(value: unknown): boolean {
  return typeof value==='string'&&/^[1-9][0-9]{0,18}$/.test(value)&&BigInt(value)<=9223372036854775807n;
}

function condition(value:unknown):value is string {
  return typeof value==='string'&&/^0x[0-9a-f]{64}$/.test(value);
}

function token(value:unknown):value is string {
  return typeof value==='string'&&/^[1-9][0-9]{0,77}$/.test(value);
}

function decodeClosedPairAccount(value:unknown, full:boolean): ClosedPairAccount | null {
  if(!exact(value,['snapshotId','snapshotVersion','cash','available','reserved','positions',...(full?['cashExpenses']:[])])
    ||!uuid(value.snapshotId)||!version(value.snapshotVersion)
    ||!money(value.cash)||!money(value.available)||!money(value.reserved)
    ||(full&&!money(value.cashExpenses))
    ||!Array.isArray(value.positions)||value.positions.length>200)return null;
  const {cash,available,reserved}=value;
  if(BigInt(cash.n)*BigInt(available.d)*BigInt(reserved.d)!==
    (BigInt(available.n)*BigInt(reserved.d)+BigInt(reserved.n)*BigInt(available.d))*BigInt(cash.d))return null;
  const positions=new Set<string>();
  for(const position of value.positions){
    if(!exact(position,['conditionId','tokenId','quantity',...(full?['cost','reserved','marketTitle','outcome']:[])])
      ||!condition(position.conditionId)||!token(position.tokenId)||!money(position.quantity))return null;
    if(full?(!money(position.cost)||!money(position.reserved)
      ||!((position.marketTitle===null&&position.outcome===null)
        ||(label(position.marketTitle,2048)&&label(position.outcome,256)))
      ||(position.quantity.n==='0'&&position.reserved.n==='0')):position.quantity.n==='0')return null;
    const key=position.conditionId+':'+position.tokenId;
    if(positions.has(key))return null;
    positions.add(key);
  }
  return value as unknown as ClosedPairAccount;
}

export function decodeClosedPairRecent(data: unknown, sessionId: string): ClosedPairActivity | null {
  if(!isClosedPairSession(sessionId)||!exact(data,['schemaVersion','sessionId','recentConfirmed','account'])
    ||(data.schemaVersion!=='paper-closed-pair-activity-v1'&&data.schemaVersion!=='paper-closed-pair-activity-v2')
    ||data.sessionId!==sessionId
    ||!Array.isArray(data.recentConfirmed)||data.recentConfirmed.length>50)return null;
  const account=decodeClosedPairAccount(data.account,data.schemaVersion==='paper-closed-pair-activity-v2');
  if(account===null)return null;
  const seen=new Set<string>();
  const purchases: ClosedPairPurchase[]=[];
  for(const item of data.recentConfirmed){
    if(!exact(item,[
      'kind','venue','executionId','settledAt','snapshotId','snapshotVersion','conditionId','tokenId',
      'marketTitle','outcome','quantity','notional','cashFee','quantityFee','cashDebited','unit',
    ])||item.kind!=='virtual_purchase'||item.venue!=='polymarket'||item.unit!=='virtual_USD'
      ||!uuid(item.executionId)||seen.has(item.executionId)||!uuid(item.snapshotId)
      ||typeof item.settledAt!=='string'||!Number.isFinite(Date.parse(item.settledAt))
      ||new Date(item.settledAt).toISOString()!==item.settledAt
      ||!version(item.snapshotVersion)||!condition(item.conditionId)||!token(item.tokenId)
      ||!((item.marketTitle===null&&item.outcome===null)||(label(item.marketTitle,2048)&&label(item.outcome,256)))
      ||![item.quantity,item.notional,item.cashFee,item.quantityFee,item.cashDebited].every(money))return null;
    seen.add(item.executionId);
    purchases.push(item as unknown as ClosedPairPurchase);
  }
  return {account,recentConfirmed:purchases};
}

/** Archived entries retain their actual observation sequence and original row. */
export function unarchivedPurchases(
  archive: readonly PaperActivityItem[], purchases: readonly ClosedPairPurchase[],
): ClosedPairPurchase[] {
  const executions=new Set<string>();
  for(const item of archive){
    if(item.decision.status==='filled')executions.add(item.decision.copy.executionId);
  }
  return purchases.filter(purchase=>!executions.has(purchase.executionId));
}
