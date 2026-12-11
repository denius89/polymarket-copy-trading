import type {MoneyValue} from './api';
export interface BuyFinancialData {
  cash:MoneyValue;
  freeCash:MoneyValue;
  reservedCash:MoneyValue;
  cashExpenses:MoneyValue;
  positions:{conditionId:string;tokenId:string;marketTitle?:string|null;outcome?:string|null;quantity:MoneyValue;cost:MoneyValue;reserved:MoneyValue}[];
}

export interface BuySession {
  schemaVersion:'live-buy-session-v1'|'live-buy-session-v2'|'live-buy-session-v3';
  sessionId:string;
  snapshotId:string;
  snapshotVersion:string;
  financial:BuyFinancialData;
  context:{summary:{traderDisplayName:string;sessionId:string;dataOrigin:'public_api';
    catalogSourceId:string;traderId:string;traderRevisionId:string}};
}

function object(value:unknown):value is Record<string,unknown> {
  return value!==null&&typeof value==='object'&&!Array.isArray(value);
}
const uuid=(value:unknown)=>typeof value==='string'&&/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(value);
function validSaleEstimate(value:unknown):boolean {
  if(!object(value))return false;
  if(value.status==='unavailable')return ['book','stale','closed','depth','minimum'].includes(String(value.reason));
  const micro=(result:unknown,signed=false)=>object(result)&&result.d==='1000000'&&
    typeof result.n==='string'&&(signed?/^-?\d{1,32}$/:/^\d{1,32}$/).test(result.n);
  if(value.status!=='estimate'||typeof value.at!=='string'||!Number.isFinite(Date.parse(value.at))||
    !micro(value.price)||!micro(value.gross)||(value.pnl!==null&&!micro(value.pnl,true)))return false;
  if(value.fee===null)return value.net===null&&value.pnl===null;
  if(!micro(value.fee)||!micro(value.net))return false;
  const gross=value.gross as MoneyValue, fee=value.fee as MoneyValue, net=value.net as MoneyValue;
  return BigInt(gross.n)-BigInt(fee.n)===BigInt(net.n);
}
const positive=(value:unknown)=>typeof value==='string'&&/^[1-9][0-9]{0,18}$/.test(value);
const rational=(value:unknown):value is MoneyValue=>object(value)&&typeof value.n==='string'&&/^(0|[1-9][0-9]{0,255})$/.test(value.n)
  &&typeof value.d==='string'&&/^[1-9][0-9]{0,255}$/.test(value.d);

export function decodeBuySession(value:unknown):BuySession|null {
  if(!object(value)||(!['live-buy-session-v1','live-buy-session-v2','live-buy-session-v3'].includes(String(value.schemaVersion)))||!uuid(value.sessionId)||!uuid(value.snapshotId)||
    !positive(value.snapshotVersion)||!positive(value.sessionVersion)||!positive(value.ledgerSequence)||
    !object(value.valuation)||value.valuation.status!=='unavailable'||
    !object(value.context)||!object(value.context.summary))return null;
  const summary=value.context.summary;
  if(summary.sessionId!==value.sessionId||summary.mode!=='paper'||summary.dataOrigin!=='public_api'||
    summary.lifecycle!=='active'||!uuid(summary.catalogSourceId)||!uuid(summary.traderId)||!uuid(summary.traderRevisionId)||
    typeof summary.traderDisplayName!=='string'||!summary.traderDisplayName.trim())return null;
  const f=value.financial;
  const settlementState=value.schemaVersion==='live-buy-session-v3';
  const saleState=value.schemaVersion==='live-buy-session-v2'||settlementState;
  const financialVersion=settlementState?'paper-buy-core-state-v3':saleState?'paper-buy-core-state-v2':'paper-buy-core-state-v1';
  if(!object(f)||f.schemaVersion!==financialVersion||f.sessionId!==value.sessionId||
    f.snapshotId!==value.snapshotId||f.version!==value.snapshotVersion||
    !rational(f.cash)||!rational(f.freeCash)||!rational(f.reservedCash)||!rational(f.cashExpenses)||
    !Array.isArray(f.positions)||f.positions.length>10_000)return null;
  if(saleState&&(!object(f.saleTotals)||!rational(f.saleTotals.grossProceeds)||
    !rational(f.saleTotals.costReleased)||!rational(f.saleTotals.sellFees)))return null;
  if(settlementState&&(!object(f.settlementTotals)||!rational(f.settlementTotals.payout)
    ||!rational(f.settlementTotals.costReleased)))return null;
  const {cash,freeCash,reservedCash}=f;
  if(BigInt(cash.n)*BigInt(freeCash.d)*BigInt(reservedCash.d)!==
    (BigInt(freeCash.n)*BigInt(reservedCash.d)+BigInt(reservedCash.n)*BigInt(freeCash.d))*BigInt(cash.d))return null;
  const positions=new Set<string>();
  for(const item of f.positions){
    if(!object(item)||typeof item.conditionId!=='string'||!/^0x[a-f0-9]{64}$/.test(item.conditionId)||
      typeof item.tokenId!=='string'||!/^(0|[1-9][0-9]{0,77})$/.test(item.tokenId)||
      !rational(item.quantity)||!rational(item.cost)||!rational(item.reserved)||
      (item.saleEstimate!==undefined&&!validSaleEstimate(item.saleEstimate))||
      (item.marketTitle!=null&&typeof item.marketTitle!=='string')||(item.outcome!=null&&typeof item.outcome!=='string'))return null;
    const key=item.conditionId+':'+item.tokenId;
    if(positions.has(key))return null;
    positions.add(key);
  }
  return value as unknown as BuySession;
}
