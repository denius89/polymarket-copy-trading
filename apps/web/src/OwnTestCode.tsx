import {forwardRef, useEffect, useImperativeHandle, useRef, useState} from 'react';
import {Button} from '@cct/ui';
import {ApiError, readOwnTestCode, type Locale} from './api';

type ShownCode = {code:string;expiresAt:number};
type ReaderState = 'idle'|'loading'|'pending'|'rate_limited'|'ready'|'expired'|'unavailable'|'denied'|'error';
export interface OwnTestCodeHandle {clear:()=>void}

export const OwnTestCode=forwardRef<OwnTestCodeHandle,{authContextId:string;challengeId:string;verificationBusy:boolean;locale:Locale}>(function OwnTestCode({authContextId,challengeId,verificationBusy,locale},ref) {
  const [state,setState]=useState<ReaderState>('idle');
  const [shown,setShown]=useState<ShownCode|null>(null);
  const [retryAt,setRetryAt]=useState(0);
  const [now,setNow]=useState(Date.now());
  const requestGeneration=useRef(0);
  const requestController=useRef<AbortController|null>(null);

  useImperativeHandle(ref,()=>({clear(){
    requestGeneration.current++;
    requestController.current?.abort();
    setShown(null);
    setState('idle');
    setRetryAt(0);
  }}),[]);

  useEffect(()=>()=>{requestGeneration.current++;requestController.current?.abort();},[]);
  useEffect(()=>{
    if(!verificationBusy)return;
    requestGeneration.current++;
    requestController.current?.abort();
    setShown(null);
    setState('idle');
    setRetryAt(0);
  },[verificationBusy]);
  useEffect(()=>{
    if(!shown)return;
    const remaining=shown.expiresAt-Date.now();
    if(remaining<=0){setShown(null);setState('expired');return;}
    const timer=window.setTimeout(()=>{setShown(null);setState('expired');},Math.min(remaining,2147483647));
    return()=>window.clearTimeout(timer);
  },[shown]);
  useEffect(()=>{
    if(retryAt<=now)return;
    const timer=window.setTimeout(()=>setNow(Date.now()),retryAt-now);
    return()=>window.clearTimeout(timer);
  },[retryAt,now]);

  async function showOwnCode(){
    if(verificationBusy||state==='loading'||state==='unavailable'||now<retryAt)return;
    requestController.current?.abort();
    const controller=new AbortController();
    requestController.current=controller;
    const generation=++requestGeneration.current;
    setShown(null);
    setState('loading');
    try {
      const result=await readOwnTestCode(authContextId,challengeId,controller.signal);
      if(generation!==requestGeneration.current)return;
      if(result.status==='pending'){
        setRetryAt(Date.now()+result.retryAfterSeconds*1000);
        setNow(Date.now());
        setState('pending');
        return;
      }
      const expiresAt=Date.parse(result.expiresAt);
      if(expiresAt<=Date.now()){setState('expired');return;}
      setShown({code:result.code,expiresAt});
      setState('ready');
    } catch(error) {
      if(generation!==requestGeneration.current)return;
      if(error instanceof ApiError&&error.status===429){
        setRetryAt(Date.now()+5000);
        setNow(Date.now());
        setState('rate_limited');
      } else if(error instanceof ApiError&&error.status===404) setState('unavailable');
      else if(error instanceof ApiError&&error.status===403) setState('denied');
      else setState('error');
    } finally {
      if(generation===requestGeneration.current)requestController.current=null;
    }
  }

  const ru=locale==='ru';
  const messages:Record<ReaderState,string>={
    idle:ru?'Для закрытого теста можно показать только свой текущий код.':'For this closed test, you can reveal only your current code.',
    loading:ru?'Проверяем доставку вашего письма…':'Checking delivery of your email…',
    pending:ru?'Письмо ещё не появилось. Проверьте снова через несколько секунд.':'The email has not arrived yet. Check again in a few seconds.',
    rate_limited:ru?'Слишком частые проверки. Подождите немного и повторите.':'Too many checks. Wait a moment and try again.',
    ready:ru?'Введите этот код в поле ниже.':'Enter this code in the field below.',
    expired:ru?'Срок действия кода истёк. Начните вход заново, чтобы запросить новый.':'This code has expired. Start sign-in again to request a new one.',
    unavailable:ru?'Текущий код недоступен. Начните вход заново, чтобы запросить новый.':'The current code is unavailable. Start sign-in again to request a new one.',
    denied:ru?'Доступ к личному тестовому коду не подтверждён.':'Access to your personal test code was not confirmed.',
    error:ru?'Не удалось подтвердить письмо. Попробуйте ещё раз позже.':'Could not confirm the email. Try again later.',
  };
  const canRead=!verificationBusy&&state!=='loading'&&state!=='unavailable'&&state!=='expired'&&now>=retryAt;

  return <section className="web-own-test-code" aria-label={ru?'Получение тестового кода':'Get a test code'}>
    <p className="web-own-test-code-title">{ru?'Ваш тестовый код':'Your test code'}</p>
    <p className="web-meta" role="status">{messages[state]}</p>
    {shown&&!verificationBusy&&<output className="web-own-test-code-value"><span className="sr-only">{ru?'Ваш текущий тестовый код: ':'Your current test code: '}</span>{shown.code}</output>}
    {state!=='ready'&&state!=='unavailable'&&state!=='expired'&&<Button type="button" variant="secondary" className="web-own-test-code-action" disabled={!canRead} onClick={()=>void showOwnCode()}>{state==='idle'?(ru?'Показать мой тестовый код':'Show my test email code'):(ru?'Проверить мой код снова':'Check my code again')}</Button>}
  </section>;
});
