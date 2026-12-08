import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {Readable} from 'node:stream';
import {INGRESS_HEADERS, ingressMac} from './apps/api/src/http/ingress.ts';
import {paperHandler} from './apps/api/src/http/handler.ts';
import {PaperService} from './apps/api/src/paper/service.ts';

const sessions=['2d3c94e5-31f0-42fb-a93e-0b822f602cc1','a43fb6ea-3855-4dc2-a43e-dfabad9887f1'];
const logins=['11111111-1111-4111-8111-111111111111','22222222-2222-4222-8222-222222222222'];
const key=Buffer.alloc(32,8);
const bodyHash=createHash('sha256').update('').digest('hex');
const fixedUuid='33333333-3333-4333-8333-333333333333';
const amounts={n:'1',d:'1'};
let reads=0;
let wrongRecord=false;
let wrongOwner=false;
const ownIds=['44444444-4444-4444-8444-444444444444','55555555-5555-4555-8555-555555555555'];
const sourcePool={async connect(){return {release(){},async query({text,values}){
  if (!text.startsWith('SELECT polygon.')) return {rows:[]};
  const {auth,session_id:sessionId}=JSON.parse(values[0]);
  assert.match(auth.cookie_digest,/^[0-9a-f]{64}$/);
  const owner=logins.indexOf(auth.login_id);
  if(owner<0)return {rows:[{reply:{http:401,reason:'AUTH_REVOKED'}}]};
  if(text==='SELECT polygon.current_identity($1::jsonb) AS reply'){
    const ownerId=ownIds[wrongOwner?1-owner:owner];
    return {rows:[{reply:{http:200,user_id:ownerId,read_context_id:ownerId,
      scope_id:fixedUuid,scope_revision:'q02-read-scope-v1:'+fixedUuid+':1'}}]};
  }
  assert.equal(text,'SELECT polygon.q04_session($1::jsonb) AS reply');
  return {rows:[{reply:sessionId!==sessions[owner]?{http:404,reason:'RESOURCE_NOT_FOUND'}:
    {http:200,session:{summary:{sessionId,mode:'paper'},financialSnapshot:{free:{n:'200',d:'1'},positions:[]}}}}]};
}};}};
const dedicatedPool={async connect(){
  let readOnly=false;
  return {release(){},async query({text,values}){
    if (text.startsWith('BEGIN')) {
      assert.equal(text,'BEGIN ISOLATION LEVEL SERIALIZABLE READ ONLY');
      readOnly=true;
    }
    if (!text.startsWith('SELECT polygon_pair_activity.')) return {rows:[]};
    assert.equal(text,'SELECT polygon_pair_activity.read_confirmed($1::uuid,$2::uuid) AS reply');
    assert.equal(values.length,2);
    assert.ok(readOnly);
    reads++;
    const [ownerId,sessionId]=values;
    const owner=ownIds.indexOf(ownerId);
    const reply=sessions[owner]!==sessionId ? {http:404,reason:'RESOURCE_NOT_FOUND'} : {
      http:200, schemaVersion:'paper-closed-pair-activity-v2',
      account:{snapshotId:fixedUuid,snapshotVersion:'3',cash:{n:'180',d:'1'},available:{n:'180',d:'1'},reserved:{n:'0',d:'1'},
        cashExpenses:{n:'1',d:'1'},positions:[{conditionId:'0x'+'0'.repeat(64),tokenId:'42',
          quantity:{n:'2',d:'1'},cost:{n:'4',d:'1'},reserved:{n:'0',d:'1'},marketTitle:'Market',outcome:'Yes'}]},
      sessionId:wrongRecord?sessions[1-owner]:sessionId,
      recentConfirmed:[{kind:'virtual_purchase',venue:'polymarket',executionId:fixedUuid,
        settledAt:'2026-12-08T14:00:00.000Z',snapshotId:fixedUuid,snapshotVersion:'3',
        conditionId:'0x'+'0'.repeat(64),tokenId:'42',marketTitle:'Market',outcome:'Yes',
        quantity:amounts,notional:amounts,cashFee:amounts,quantityFee:amounts,cashDebited:amounts,unit:'virtual_USD'}],
    };
    return {rows:[{reply}]};
  }};
}};
const service=new PaperService({pool:sourcePool,dedicatedPool,startEnabled:false});
const handler=paperHandler({origin:'https://localhost:18444',service,
  ingress:{mode:'gateway-monotonic-v1',readKey:()=>key},readCredentialKey:()=>key});
async function fetchActivity(sid, login, signed=true, query='requestSchemaVersion=v1') {
  const request=Readable.from([]);
  const url='/api/sessions/'+sid+'/activity/recent-confirmed?'+query;
  const deadline=(process.hrtime.bigint()+3_000_000_000n).toString();
  const rawHeaders=['host','localhost:18444'];
  if (signed) rawHeaders.push(INGRESS_HEADERS[0],deadline,INGRESS_HEADERS[1],bodyHash,INGRESS_HEADERS[2],
    ingressMac(key,'GET',url,bodyHash,deadline).toString('base64url'));
  if (login) rawHeaders.push('x-shadow-login-id',login,'cookie',
    '__Host-shadow-user-login-'+login+'='+Buffer.alloc(32,7).toString('base64url'));
  Object.assign(request,{method:'GET',url,rawHeaders});
  let result;
  await handler(request,{destroyed:false,writeHead(status,headers){result={status,headers};},
    end(body){result.body=JSON.parse(body);}});
  return result;
}
assert.equal((await fetchActivity(sessions[0],logins[0],false)).status,503);
assert.equal((await fetchActivity(sessions[0],null)).status,401);
assert.equal((await fetchActivity(fixedUuid,logins[0])).status,404);
assert.equal((await fetchActivity(sessions[0],logins[0],true,'requestSchemaVersion=v2')).status,400);
assert.equal((await fetchActivity(sessions[0],fixedUuid)).status,401);
assert.equal(reads,0);
for (const index of [0,1]) {
  const own=await fetchActivity(sessions[index],logins[index]);
  assert.equal(own.status,200);
  assert.equal(own.headers['Cache-Control'],'no-store');
  assert.equal(own.body.sessionId,sessions[index]);
  assert.equal(own.body.recentConfirmed.length,1);
  assert.deepEqual(own.body.account.cash,{n:'180',d:'1'});
  assert.deepEqual(own.body.account.cashExpenses,{n:'1',d:'1'});
  assert.deepEqual(own.body.account.positions.map(row=>row.tokenId),['42']);
  assert.equal((await fetchActivity(sessions[1-index],logins[index])).status,404);
}
assert.equal(reads,2);
wrongOwner=true;
assert.equal((await fetchActivity(sessions[0],logins[0])).status,404);
wrongOwner=false;
wrongRecord=true;
assert.equal((await fetchActivity(sessions[0],logins[0])).status,503);
assert.equal(reads,4);
console.log('Scoped HTTP fixture passed: 2 owners, 2 cross-session denials, unsigned/auth/unknown/query refusal, mismatched SQL fails closed.');
