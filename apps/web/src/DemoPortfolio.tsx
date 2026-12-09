import {Card} from '@cct/ui';
import type {LimitlessBuySnapshot} from './limitlessBuy';
import type {CurrentSessionResponse, Locale, MoneyValue} from './api';

const text={
  ru:{available:'Доступно',reserve:'В резерве',fees:'Комиссии',positions:'Позиции',
    quantity:'Количество долей',pending:'Ожидают подтверждения',cost:'Себестоимость',unknown:'Название рынка недоступно',
    empty:'Открытых позиций пока нет.'},
  en:{available:'Available',reserve:'Reserved',fees:'Fees',positions:'Positions',
    quantity:'Shares',pending:'Awaiting confirmation',cost:'Cost basis',unknown:'Market title unavailable',
    empty:'There are no open positions yet.'},
};

function micros(n:string):MoneyValue{return {n,d:'1000000'};}
function formatAmount(value:MoneyValue,locale:Locale,digits:number){
  const denominator=BigInt(value.d);
  const scale=10n**BigInt(digits);
  const rounded=(BigInt(value.n)*scale*2n+denominator)/(denominator*2n);
  const formatted=new Intl.NumberFormat(locale,{maximumFractionDigits:0});
  const separator=Intl.NumberFormat(locale).formatToParts(0.1).find(part=>part.type==='decimal')?.value??'.';
  const fraction=(rounded%scale).toString().padStart(digits,'0');
  return `${formatted.format(rounded/scale)}${separator}${fraction}`;
}
function cash(value:MoneyValue,locale:Locale){return `${formatAmount(value,locale,2)} USD`;}

interface Portfolio {
  label:string;
  available:MoneyValue;
  reserved:MoneyValue;
  fees?:MoneyValue;
  positions:{key:string;title:string|null|undefined;outcome:string|null|undefined;quantity:MoneyValue;cost:MoneyValue;pending?:MoneyValue}[];
}
export function portfolioFrom(data:CurrentSessionResponse|null):Portfolio|null {
  if(data?.buySession){
    const {financial,context}=data.buySession;
    return {
      label:`${context.summary.traderDisplayName} · Polymarket`,
      available:financial.freeCash,
      reserved:financial.reservedCash,
      fees:financial.cashExpenses,
      positions:financial.positions.filter(position=>position.quantity.n!=='0').map(position=>({
        key:`${position.conditionId}:${position.tokenId}`,title:position.marketTitle,outcome:position.outcome,
        quantity:position.quantity,cost:position.cost,
      })),
    };
  }
  if(!data?.limitlessBuy||!data.session)return null;
  const {balance,positions}=data.limitlessBuy;
  return {
    label:`${data.session.summary.traderDisplayName} · Limitless`,
    available:micros(balance.availableMicros),
    reserved:micros(balance.reservedMicros),
    positions:positions.map(position=>({
      key:`${position.marketId}:${position.outcomeId}`,title:position.marketTitle,outcome:position.outcomeTitle,
      quantity:micros(position.confirmedQuantityMicros),cost:micros(position.confirmedCostMicros),
      pending:micros(position.pendingQuantityMicros),
    })),
  };
}

export function PortfolioBalance({portfolio,locale}:{portfolio:Portfolio;locale:Locale}){
  const t=text[locale];
  return <Card className="p-5">
    <strong>{portfolio.label}</strong>
    <dl className="mt-3 web-stack">
      <div className="web-kv"><dt>{t.available}</dt><dd>{cash(portfolio.available,locale)}</dd></div>
      <div className="web-kv"><dt>{t.reserve}</dt><dd>{cash(portfolio.reserved,locale)}</dd></div>
      {portfolio.fees&&<div className="web-kv"><dt>{t.fees}</dt><dd>{cash(portfolio.fees,locale)}</dd></div>}
    </dl>
  </Card>;
}

export function PortfolioPositions({portfolio,locale}:{portfolio:Portfolio;locale:Locale}){
  const t=text[locale];
  return <Card className="p-5">
    {!portfolio.positions.length?<p className="mt-3 text-secondary">{t.empty}</p>:
      <ul className="web-stack mt-3">{portfolio.positions.map(position=><li key={position.key} className="web-empty-list">
        <strong>{position.title??t.unknown}</strong>
        {position.outcome&&<p>{position.outcome}</p>}
        <dl>
          <div className="web-kv"><dt>{t.quantity}</dt><dd>{formatAmount(position.quantity,locale,6)}</dd></div>
          <div className="web-kv"><dt>{t.cost}</dt><dd>{cash(position.cost,locale)}</dd></div>
          {position.pending&&position.pending.n!=='0'&&<div className="web-kv"><dt>{t.pending}</dt><dd>{formatAmount(position.pending,locale,6)}</dd></div>}
        </dl>
      </li>)}</ul>}
  </Card>;
}

export function LimitlessActivity({snapshot,trader,locale}:{snapshot:LimitlessBuySnapshot;trader:string;locale:Locale}) {
  const ru=locale==='ru';
  const date=new Intl.DateTimeFormat(locale,{dateStyle:'medium',timeStyle:'short'});
  const fills=snapshot.activity.map(item=>({...item,kind:'buy' as const}));
  const skips=(snapshot.skippedActivity??[]).map(item=>({...item,kind:'skip' as const}));
  const rows=[...fills,...skips].sort((a,b)=>Date.parse(b.at)-Date.parse(a.at));
  return <Card className="p-5">
    {rows.length===0?<p>{ru?'Событий пока нет.':'No activity yet.'}</p>:
      <ul className="web-stack">{rows.map(item=><li key={item.kind+':'+item.id} className="web-empty-list">
        <p className="web-meta">{trader} · Limitless</p>
        <strong>{item.marketTitle}</strong>
        <p>{item.outcomeTitle} · <time dateTime={item.at}>{date.format(new Date(item.at))}</time></p>
        {item.kind==='skip'?<p>{ru?'Пропущено':'Skipped'}</p>:
          item.state==='confirmed'?<p>{ru?'Виртуальная покупка':'Virtual purchase'} · {cash(micros(item.debitMicros),locale)}</p>:
          <p>{item.state==='pending'?(ru?'Ожидает подтверждения':'Awaiting confirmation'):(ru?'Отменено':'Reverted')}</p>}
      </li>)}</ul>}
  </Card>;
}
