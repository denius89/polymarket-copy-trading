import {decodeClosedPairRecent, isClosedPairSession} from './closedPairRecent.js';

const status = document.querySelector('#status');
const accountSection = document.querySelector('#account');
const balance = document.querySelector('#balance');
const positions = document.querySelector('#positions');
const emptyPositions = document.querySelector('#empty-positions');
const emptyPurchases = document.querySelector('#empty-purchases');
const rows = document.querySelector('#purchases');
const login = document.querySelector('#login');
const refresh = document.querySelector('#refresh');
const uuid=/^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/;
const date = new Intl.DateTimeFormat('ru', {
  dateStyle:'medium',timeStyle:'short',timeZone:'Europe/Warsaw',
});
const integer = new Intl.NumberFormat('ru');

function format({n,d}, digits, unit='') {
  const scale=10n**BigInt(digits);
  const divisor=BigInt(d);
  const rounded=(BigInt(n)*scale*2n+divisor)/(divisor*2n);
  return integer.format(rounded/scale)+','+(rounded%scale).toString().padStart(digits,'0')+unit;
}

function element(name,text) {
  const tag=document.createElement(name);
  if(text!==undefined)tag.textContent=text;
  return tag;
}

function activityRow(purchase) {
  const item=element('li');
  const settled=element('time',date.format(new Date(purchase.settledAt)));
  settled.dateTime=purchase.settledAt;
  item.append(element('h2',purchase.marketTitle??'Виртуальная покупка'),settled);
  if(purchase.outcome!==null)item.append(element('p','Исход '+purchase.outcome));
  const values=element('dl');
  for(const [label,value] of [
    ['Списано с демо-баланса',format(purchase.cashDebited,2,' USD')],
    ['Количество долей',format(purchase.quantity,6)],
    ['Сумма покупки',format(purchase.notional,2,' USD')],
    ['Денежная комиссия',format(purchase.cashFee,2,' USD')],
    ...(purchase.quantityFee.n==='0'?[]:[['Комиссия в долях',format(purchase.quantityFee,6)]]),
  ]){
    const pair=element('div');
    pair.append(element('dt',label),element('dd',value));
    values.append(pair);
  }
  item.append(values);
  return item;
}

function renderAccount({account,recentConfirmed}) {
  for(const [label,value] of [
    ['На демо-счёте',account.cash],['Доступно',account.available],['В резерве',account.reserved],
  ]){
    const metric=element('div');
    metric.append(element('dt',label),element('dd',format(value,2,' USD')));
    balance.append(metric);
  }
  for(const position of account.positions){
    const row=element('li');
    const market=recentConfirmed.find(purchase=>purchase.conditionId===position.conditionId&&purchase.tokenId===position.tokenId);
    row.append(element('h3',market?.marketTitle??'Рынок '+position.conditionId.slice(0,10)+'…'));
    if(market?.outcome)row.append(element('p','Исход '+market.outcome));
    row.append(element('p','Количество долей '+format(position.quantity,6)));
    positions.append(row);
  }
  for(const purchase of recentConfirmed)rows.append(activityRow(purchase));
  emptyPositions.hidden=account.positions.length!==0;
  emptyPurchases.hidden=recentConfirmed.length!==0;
  accountSection.hidden=false;
}

function clearAccount() {
  accountSection.hidden=true;
  rows.replaceChildren();
  balance.replaceChildren();
  positions.replaceChildren();
}

async function read(path,selectedLogin,signal) {
  const response=await fetch(path,{headers:{'X-Shadow-Login-Id':selectedLogin},
    credentials:'same-origin',cache:'no-store',signal});
  if(!response.ok)throw Object.assign(new Error('Read failed'),{status:response.status});
  return response.json();
}

let active;
async function load() {
  active?.abort();
  const controller=new AbortController();
  active=controller;
  clearAccount();
  status.textContent='Загружаем демо-сессию…';
  login.hidden=true;
  refresh.hidden=true;
  const selectedLogin=sessionStorage.getItem('shadow.selectedLoginId');
  if(!selectedLogin||!uuid.test(selectedLogin)){
    status.textContent='Войдите в закрытое демо. После входа снова откройте эту страницу в той же вкладке.';
    login.hidden=false;
    return;
  }
  try{
    const current=await read('/api/sessions/current?requestSchemaVersion=v1',selectedLogin,controller.signal);
    const sessionId=current?.session?.context?.summary?.sessionId??current?.session?.summary?.sessionId;
    if(typeof sessionId!=='string'||!isClosedPairSession(sessionId)){
      status.textContent='Для вашей текущей демо-сессии этот просмотр недоступен.';
      return;
    }
    const response=await read('/api/sessions/'+sessionId+'/activity/recent-confirmed?requestSchemaVersion=v1',
      selectedLogin,controller.signal);
    const activity=decodeClosedPairRecent(response,sessionId);
    if(activity===null)throw new Error('Invalid activity');
    if(controller.signal.aborted||sessionStorage.getItem('shadow.selectedLoginId')!==selectedLogin)return;
    renderAccount(activity);
    status.textContent='';
    refresh.hidden=false;
  }catch(error){
    if(controller.signal.aborted)return;
    if(error?.status===401){
      status.textContent='Войдите в закрытое демо. После входа снова откройте эту страницу в той же вкладке.';
      login.hidden=false;
    }else if(error?.status===404){
      status.textContent='Для вашей текущей демо-сессии этот просмотр недоступен.';
    }else{
      status.textContent='Не удалось загрузить данные демо-сессии.';
      refresh.hidden=false;
    }
  }
}

refresh.addEventListener('click',load);
window.addEventListener('pagehide',()=>{
  active?.abort();
  clearAccount();
});
window.addEventListener('pageshow',load);
