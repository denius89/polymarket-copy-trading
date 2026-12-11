import React,{useEffect,useRef,useState} from 'react';
import {Button,Notice} from '@cct/ui';
import {Link} from 'react-router-dom';
import {api,ApiError,getSelectedLoginId,type Locale} from './api';
import {createClosedArchivePager,type ArchiveState} from './closedActivityArchive';
import './closed-activity-archive.css';

const pageSize=20;

export function ClosedArchiveActivity({sessionId,trader,locale,routed=false}:{sessionId:string;trader:string;locale:Locale;routed?:boolean}) {
  const [history,setHistory]=useState<ArchiveState|null>(null);
  const [failure,setFailure]=useState<unknown>(null);
  const [page,setPage]=useState(1);
  const [status,setStatus]=useState('all');
  const pager=useRef<ReturnType<typeof createClosedArchivePager>|null>(null);
  const loginId=getSelectedLoginId();
  const tr=(ru:string,en:string)=>locale==='ru'?ru:en;
  useEffect(()=>{
    const controller=new AbortController();
    const reader=createClosedArchivePager(sessionId,controller.signal,async (cursor,limit)=>{
      const query=new URLSearchParams({requestSchemaVersion:'v1',afterSequence:cursor,limit:String(limit)});
      const {data}=await api<unknown>(`/api/sessions/${sessionId}/activity?${query}`,{},{signal:controller.signal,loginId});
      if(loginId!==getSelectedLoginId())throw new ApiError(401,'AUTH_REQUIRED');
      return data;
    },setHistory,setFailure,routed);
    pager.current=reader;
    void reader.refresh();
    return ()=>{controller.abort();pager.current=null;};
  },[sessionId,loginId,routed]);
  const needsLogin=failure instanceof ApiError&&failure.status===401;
  const items=(needsLogin?[]:history?.items??[]).filter(item=>status==='all'||item.status===status);
  const pages=Math.max(1,Math.ceil(items.length/pageSize));
  const selected=Math.min(pages,page);
  const links=pages<=7?Array.from({length:pages},(_,i)=>i+1):
    [...new Set([1,selected-2,selected-1,selected,selected+1,selected+2,pages])]
      .filter(number=>number>=1&&number<=pages);
  const time=new Intl.DateTimeFormat(locale,{dateStyle:'medium',timeStyle:'short',timeZone:'Europe/Warsaw'});
  return <div className="web-stack">
    {failure!==null&&<Notice tone="warning">
      {needsLogin?tr('Войдите снова, чтобы открыть историю.','Sign in again to view activity.'):
        tr('Не удалось обновить историю.','Could not refresh activity.')}
      {needsLogin?<Link className="ui-btn ui-btn-secondary web-inline-action" to="/login" onClick={()=>sessionStorage.setItem('shadow.afterLogin','/activity')}>
        {tr('Войти','Sign in')}
      </Link>:<Button variant="secondary" onClick={()=>void pager.current?.refresh()}>{tr('Обновить','Refresh')}</Button>}
    </Notice>}
    {!history&&failure===null&&<p role="status">{tr('Загружаем события…','Loading activity…')}</p>}
    {history&&!needsLogin&&<>
      <label className="closed-activity-status">{tr('Статус','Status')}
        <select className="ui-field" value={status} onChange={event=>{setStatus(event.target.value);setPage(1);}}>
          <option value="all">{tr('Все статусы','All statuses')}</option>
          <option value="filled">{tr('Виртуальная покупка','Virtual purchase')}</option>
          <option value="skipped">{tr('Пропущено','Skipped')}</option>
          <option value="pending">{tr('В ожидании','Pending')}</option>
        </select>
      </label>
      {items.length===0&&<p>{tr('Событий пока нет.','No activity yet.')}</p>}
      <ul className="closed-activity-list">
        {items.slice((selected-1)*pageSize,selected*pageSize).map(item=><li key={item.activityId}>
          <div className="web-history-detail">
            <p className="web-meta"><strong>{trader}</strong> · Polymarket</p>
            <h3>{item.market??(item.side==='BUY'?tr('Покупка трейдера','Trader buy'):tr('Продажа трейдера','Trader sale'))}</h3>
            <div className="closed-activity-meta web-meta">
              {item.outcome&&<span>{tr('Исход','Outcome')} <strong>{item.outcome}</strong></span>}
              <time dateTime={item.at}>{time.format(new Date(item.at))}</time>
              <span className="web-trader-badge" data-status={item.status}>
                {item.status==='filled'?tr('Виртуальная покупка','Virtual purchase'):
                  item.status==='skipped'?tr('Пропущено','Skipped'):tr('В ожидании','Pending')}
              </span>
            </div>
          </div>
        </li>)}
      </ul>
      {pages>1&&<nav className="closed-activity-pages" aria-label={tr('Страницы активности','Activity pages')}>
        {links.map(number=><Button key={number} variant="secondary"
          aria-current={number===selected?'page':undefined} onClick={()=>setPage(number)}>{number}</Button>)}
      </nav>}
      {history.earlier&&<Button variant="secondary" disabled={history.loadingEarlier} onClick={()=>void pager.current?.loadEarlier()}>
        {history.loadingEarlier?tr('Загружаем ранние события…','Loading earlier activity…'):
          tr('Более ранние события','Earlier activity')}
      </Button>}
    </>}
  </div>;
}
