// Private future inner component. No HTTP route, credentials, profile activation,
// automatic transaction, retry, or replacement for the live session projections.
const exact=(x,keys)=>x&&typeof x==='object'&&!Array.isArray(x)&&Object.keys(x).sort().join(',')===keys.split(' ').sort().join(',');
const uuid=x=>typeof x==='string'&&/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(x);
const ident=x=>typeof x==='string'&&x.length>0&&x.length<=256&&!/[\x00-\x1f\x7f]/.test(x);
const uint=x=>typeof x==='string'&&/^(0|[1-9][0-9]{0,18})$/.test(x)&&BigInt(x)<=9223372036854775807n;
export class CoreRecordUnavailable extends Error{constructor(){super('private_core_record_unavailable');}}
const check=x=>{if(!x)throw new CoreRecordUnavailable();};
const gcd=(a,b)=>b===0n?a:gcd(b,a%b);
function rational(q){
  check(exact(q,'n d')&&typeof q.n==='string'&&typeof q.d==='string'&&/^(0|[1-9][0-9]{0,255})$/.test(q.n)&&/^[1-9][0-9]{0,255}$/.test(q.d));
  const n=BigInt(q.n),d=BigInt(q.d);check(gcd(n,d)===1n);return {n,d};
}
const equal=(a,b)=>a.n*b.d===b.n*a.d;
const add=(a,b)=>({n:a.n*b.d+b.n*a.d,d:a.d*b.d});
const deepFreeze=x=>{if(x&&typeof x==='object'){for(const v of Object.values(x))deepFreeze(v);Object.freeze(x);}return x;};
const copy=x=>deepFreeze(structuredClone(x));
function day(s){
  if(typeof s!=='string'||!/^\d{4}-\d{2}-\d{2}$/.test(s))return false;
  const d=new Date(s+'T00:00:00.000Z');return Number.isFinite(d.getTime())&&d.toISOString().slice(0,10)===s;
}

export function decodeCoreState(value,sessionId){
  const hasPayouts=value?.schemaVersion==='paper-buy-core-state-v3';
  const keys='schemaVersion sessionId version snapshotId cash reservedCash freeCash cashExpenses positions daily';
  check(uuid(sessionId)&&exact(value,keys+(hasPayouts?' saleTotals settlementTotals':'')));
  if(hasPayouts){
    check(exact(value.saleTotals,'grossProceeds costReleased sellFees'));
    for(const q of Object.values(value.saleTotals))check(rational(q).n===0n);
    check(exact(value.settlementTotals,'payout costReleased'));
    for(const q of Object.values(value.settlementTotals))rational(q);
  }
  check((value.schemaVersion==='paper-buy-core-state-v1'||hasPayouts)&&value.sessionId===sessionId&&uint(value.version)&&BigInt(value.version)>0n&&uuid(value.snapshotId));
  const cash=rational(value.cash),reserved=rational(value.reservedCash),free=rational(value.freeCash);rational(value.cashExpenses);
  check(equal(cash,add(reserved,free)));
  check(Array.isArray(value.positions)&&value.positions.length<=10000&&Array.isArray(value.daily)&&value.daily.length<=10000);
  let prev=null;
  for(const p of value.positions){
    check(exact(p,'conditionId tokenId cost quantity reserved')&&ident(p.conditionId)&&ident(p.tokenId));
    rational(p.cost);rational(p.quantity);rational(p.reserved);
    if(prev)check(prev.conditionId<p.conditionId||(prev.conditionId===p.conditionId&&prev.tokenId<p.tokenId));
    prev=p;
  }
  let lastDay=null;
  for(const d of value.daily){
    check(exact(d,'day used reserved')&&day(d.day)&&(!lastDay||lastDay<d.day));
    rational(d.used);rational(d.reserved);lastDay=d.day;
  }
  return copy(value);
}
