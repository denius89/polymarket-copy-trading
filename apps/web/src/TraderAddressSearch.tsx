import {useEffect, useRef, useState} from 'react';
import {Link} from 'react-router-dom';
import {Button, Field, Notice} from '@cct/ui';
import {findTraderByAddress} from './api';
import type {Locale, Trader, TraderAddressReply, VenueCode} from './api';

const labels = {
  ru: {
    address: 'Адрес трейдера', search: 'Найти', loading: 'Ищем…',
    invalid: 'Введите адрес кошелька, начинающийся с 0x.',
    missing: 'По этому адресу трейдер не найден.',
    unavailable: 'Демо-копирование для этого трейдера пока недоступно.',
    lastTrade: 'Последняя сделка', profile: 'Открыть профиль',
  },
  en: {
    address: 'Trader address', search: 'Find', loading: 'Searching…',
    invalid: 'Enter a wallet address starting with 0x.',
    missing: 'No trader was found at this address.',
    unavailable: 'Demo copying is currently unavailable for this trader.',
    lastTrade: 'Last trade', profile: 'Open profile',
  },
};

export function TraderAddressSearch({venue,locale,onSelect,describeError}:{
  venue: VenueCode;
  locale: Locale;
  onSelect: (trader:Trader)=>void;
  describeError: (error:unknown,locale:Locale)=>string;
}) {
  const text=labels[locale];
  const [address,setAddress]=useState('');
  const [result,setResult]=useState<TraderAddressReply|null>(null);
  const [problem,setProblem]=useState('');
  const [busy,setBusy]=useState(false);
  const request=useRef<AbortController|null>(null);
  useEffect(()=>()=>{request.current?.abort();},[]);

  async function search() {
    request.current?.abort();
    setResult(null);
    const wallet=address.trim();
    if(!/^0x[0-9a-f]{40}$/i.test(wallet)){
      setBusy(false);
      setProblem(text.invalid);
      return;
    }
    const controller=new AbortController();
    request.current=controller;
    setBusy(true);
    setProblem('');
    try {
      const match=await findTraderByAddress(venue,wallet,controller.signal);
      if(!controller.signal.aborted)setResult(match);
    } catch(error) {
      if(!controller.signal.aborted)setProblem(describeError(error,locale));
    } finally {
      if(!controller.signal.aborted)setBusy(false);
    }
  }

  return <div className="web-stack">
    <form className="flex flex-wrap items-end gap-2" onSubmit={event=>{event.preventDefault();void search();}}>
      <div className="flex-1 min-w-48">
        <Field label={text.address} autoComplete="off" spellCheck={false} value={address} onChange={event=>{
          request.current?.abort();
          setAddress(event.target.value);
          setBusy(false);
          setResult(null);
          setProblem('');
        }} required/>
      </div>
      <Button type="submit" variant="secondary" disabled={busy}>{busy?text.loading:text.search}</Button>
    </form>
    {problem&&<Notice tone="error">{problem}</Notice>}
    {result?.trader&&<Link className="ui-card web-trader-card"
      to={`/traders/${venue}/${result.trader.traderId}`}
      onClick={()=>{if(result.trader)onSelect(result.trader);}}>
      <span className="font-semibold">{result.trader.displayName}</span>
      <span className="text-sm text-secondary">{text.profile}</span>
    </Link>}
    {result?.profile&&<Notice>
      <div className="web-stack">
        <div className="font-semibold break-all">{result.profile.displayName??result.profile.externalTraderId}</div>
        {result.profile.lastTradeAt&&<div>{text.lastTrade} {new Date(result.profile.lastTradeAt).toLocaleString(locale)}</div>}
        <div>{text.unavailable}</div>
      </div>
    </Notice>}
    {result&&!result.trader&&!result.profile&&<Notice>{text.missing}</Notice>}
  </div>;
}
