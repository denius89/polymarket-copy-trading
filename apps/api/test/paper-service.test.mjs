import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { PaperService } from '../src/paper/service.ts';
import { id, at, identity, request, ref, receipt, draft, review, session } from './paper-fixtures.mjs';
const calendar=JSON.parse(readFileSync(process.env.CCT_CALENDAR_PROFILE_FILE??new URL('./calendar-profile.local.json',import.meta.url),'utf8'));
const proof={login_id:id(9),cookie_digest:'a'.repeat(64)};
function setup(overrides={},startEnabled=true,financialReadEnabled=false){
  const calls=[];
  const pool={async connect(){return {async query(q){
    calls.push({text:q.text,args:q.values?.[0]});
    if(q.text==='COMMIT'&&overrides.commitError)throw new Error('lost ACK');
    const name=/^SELECT polygon\.([a-z0-9_]+)/.exec(q.text)?.[1];if(!name)return {rows:[]};
    const replies={current_identity:identity(),c04_save:{http:201,command_ref:ref(),receipt:receipt()},q03_draft:draft(),c05_validate:review(),
      c06_prepare:{http:200,prepared:true,ticket_id:id(90),started_at:at,iana_timezone:'Europe/Warsaw'},
      c06_finish:{http:201,command_ref:ref('C06'),receipt:receipt('C06')},q04_session:session(),...overrides};
    return {rows:[{reply:replies[name]}]};
  },release(){}};}};
  return {service:new PaperService({pool,calendar,startEnabled,financialReadEnabled,cursor:{page(){throw new Error('not used');}}}),calls};
}
test('save encodes raw privately, returns original receipt, and commits only after decoding current navigation',async()=>{
  const {service,calls}=setup();const body=request();body.rawBudget='\0';
  const reply=await service.execute(proof,{kind:'save',draftId:null,body});
  assert.equal(reply.status,201);assert.equal(reply.body.receipt.result.draftId,id(20));
  const call=calls.find(c=>c.text.includes('polygon.c04_save'));const privateBody=JSON.parse(call.args);
  assert.equal(privateBody.raw_encoding,'utf8-base64-v1');assert.equal(privateBody.request.rawBudget,'AA==');
  assert.equal(calls.at(-1).text,'COMMIT');
});
test('validate persists own review and does not fabricate CommandReceipt',async()=>{
  const {service,calls}=setup();const reply=await service.execute(proof,{kind:'validate',body:{requestSchemaVersion:'v1',draftId:id(20),expectedDraftVersion:'1',proposedTimezone:'Europe/Warsaw'}});
  assert.equal(reply.status,200);assert.equal(reply.body.review.reviewId,id(22));assert.ok(!('receipt'in reply.body));
  assert.equal(calls.at(-1).text,'COMMIT');
});
test('start prepares/calculates/finishes in one transaction with exact profile metadata',async()=>{
  const {service,calls}=setup();const reply=await service.execute(proof,{kind:'start',body:{requestSchemaVersion:'v1',clientCommandId:id(71),reviewId:id(22),expectedDraftVersion:'1',expectedSlot:{state:'absent'}}});
  assert.equal(reply.status,201);assert.equal(reply.body.nextAction,'view_session');
  const finish=JSON.parse(calls.find(c=>c.text.includes('polygon.c06_finish')).args);
  assert.equal(finish.evaluation_deadline_at,'2026-11-18T10:00:00.000Z');assert.equal(finish.timezone_database_version,calendar.tzdb);
  assert.equal(finish.deadline_calculation_version,'paper-evaluation-deadline-v1');assert.equal(finish.ticket_id,id(90));
  assert.equal(calls.filter(c=>c.text==='BEGIN ISOLATION LEVEL SERIALIZABLE').length,1);
});
test('disabled START does not obtain a connection or create a ticket',async()=>{
  const {service,calls}=setup({},false);const reply=await service.execute(proof,{kind:'start',body:{requestSchemaVersion:'v1',clientCommandId:id(71),reviewId:id(22),expectedDraftVersion:'1',expectedSlot:{state:'absent'}}});
  assert.equal(reply.status,503);assert.equal(calls.length,0);
});
test('unknown COMMIT emits only error and original commandRef, never receipt or a new key',async()=>{
  const {service,calls}=setup({commitError:true});const reply=await service.execute(proof,{kind:'save',draftId:null,body:request()});
  assert.equal(reply.status,503);assert.equal(reply.body.reasonCode,'SERVICE_UNAVAILABLE');assert.ok(!('receipt'in reply.body));
  assert.deepEqual(reply.body.nextActionParams.commandRef,ref());assert.equal(reply.body.nextAction,'resolve_command');
  assert.equal(calls.filter(c=>c.text.includes('polygon.c04_save')).length,1);
});
test('malformed prepared result and corrupt owned session are technical failures before COMMIT',async()=>{
  const {service,calls}=setup({c06_prepare:{http:200,prepared:true,ticket_id:id(90),started_at:'bad',iana_timezone:'UTC'}});
  const reply=await service.execute(proof,{kind:'start',body:{requestSchemaVersion:'v1',clientCommandId:id(71),reviewId:id(22),expectedDraftVersion:'1',expectedSlot:{state:'absent'}}});
  assert.equal(reply.status,503);assert.ok(!calls.some(c=>c.text==='COMMIT'));
  const bad=session();delete bad.session.financialSnapshot;
  const x=setup({q04_session:bad});const read=await x.service.execute(proof,{kind:'session',sessionId:null});
  assert.equal(read.body.reasonCode,'RECORD_UNAVAILABLE');assert.ok(!('session'in read.body));
});

test('financial reads preserve the owned empty session and reject a foreign financial response',async()=>{
  const base=session();
  base.session.summary.dataOrigin='public_api';
  base.session.financialSnapshot.dataOrigin='public_api';
  const sid=base.session.summary.sessionId;
  const overrides={
    buy_session_read_v1:{http:200,schemaVersion:'live-buy-session-v1',sessionId:sid,buyState:null},
    q04_session:base,
    limitless_buy_read_v1:{http:404,reason:'RESOURCE_NOT_FOUND'},
  };
  const enabled=setup(overrides,true,true);
  const own=await enabled.service.execute(proof,{kind:'session',sessionId:sid});
  assert.equal(own.status,200);
  assert.equal(own.body.session.summary.sessionId,sid);
  assert.equal(own.body.limitlessBuy,null);
  assert.equal(enabled.calls.at(-1).text,'COMMIT');

  const wrong=setup({...overrides,buy_session_read_v1:{...overrides.buy_session_read_v1,sessionId:id(99)}},true,true);
  const failed=await wrong.service.execute(proof,{kind:'session',sessionId:sid});
  assert.equal(failed.status,503);
  assert.ok(!('session' in failed.body));
  assert.equal(wrong.calls.at(-1).text,'ROLLBACK');
  assert.ok(!wrong.calls.some(c=>c.text.includes('polygon.q04_session')));
});

test('owned funded projections return a position and the exact virtual debit on both venues',async()=>{
  const base=session();
  base.session.summary.dataOrigin='public_api';
  base.session.financialSnapshot.dataOrigin='public_api';
  const sid=base.session.summary.sessionId;
  const snapshotId=id(32);
  const position={
    conditionId:'0x'+'1'.repeat(64),tokenId:'2',
    quantity:{n:'24',d:'1'},cost:{n:'39',d:'2'},reserved:{n:'0',d:'1'},
  };
  const pol={http:200,schemaVersion:'live-buy-session-v1',sessionId:sid,sessionVersion:'2',snapshotId,
    snapshotVersion:'2',ledgerSequence:'2',asOf:at,ianaTimezone:'Europe/Warsaw',valuation:{status:'unavailable'},
    financial:{schemaVersion:'paper-buy-core-state-v1',sessionId:sid,snapshotId,version:'2',
      cash:{n:'80',d:'1'},freeCash:{n:'80',d:'1'},reservedCash:{n:'0',d:'1'},cashExpenses:{n:'1',d:'2'},positions:[position],daily:[]},
    context:{summary:{...base.session.summary,sessionVersion:'2',snapshotVersion:'2',controlState:'paper_copying',
      contentState:'HAS_ACTIVITY',coverageState:'trade_data_unvalued'},settings:base.session.settings},
    positionLabels:[{conditionId:position.conditionId,tokenId:'2',marketTitle:'Market',outcome:'Yes'}],
    dailyContext:{day:'2026-11-04',timezone:'Europe/Warsaw',used:{n:'20',d:'1'},reserved:{n:'0',d:'1'},limit:{n:'20',d:'1'},nextResetAt:'2026-11-04T23:00:00.000Z',asOf:at}};
  const pm=setup({buy_session_read_v1:pol},true,true);
  const pmReply=await pm.service.execute(proof,{kind:'session',sessionId:sid});
  assert.equal(pmReply.status,200);
  assert.deepEqual(pmReply.body.session.financial.freeCash,{n:'80',d:'1'});
  assert.equal(pmReply.body.session.financial.positions[0].marketTitle,'Market');
  assert.ok(!pm.calls.some(call=>call.text.includes('limitless_buy_read')));

  const metadata={marketId:position.conditionId,outcomeId:'2',marketTitle:'Market',outcomeTitle:'Yes'};
  const ll={http:200,schemaVersion:'limitless-buy-snapshot-v1',sessionId:sid,revision:'2',
    balance:{openingMicros:'100000000',reservedMicros:'0',availableMicros:'80000000',debitedMicros:'20000000'},
    positions:[{...metadata,pendingQuantityMicros:'0',confirmedQuantityMicros:'24000000',confirmedCostMicros:'19500000',confirmedFeeMicros:'500000'}],
    activity:[{...metadata,id:'buy:'+'a'.repeat(64),side:'BUY',state:'confirmed',quantityMicros:'24000000',
      grossMicros:'19500000',feeMicros:'500000',debitMicros:'20000000',at,transactionHash:'0x'+'b'.repeat(64)}]};
  const limit=setup({buy_session_read_v1:{http:200,schemaVersion:'live-buy-session-v1',sessionId:sid,buyState:null},
    q04_session:base,limitless_buy_read_v1:ll},true,true);
  const llReply=await limit.service.execute(proof,{kind:'session',sessionId:sid});
  assert.equal(llReply.status,200);
  assert.deepEqual(llReply.body.limitlessBuy,ll);
  assert.equal(limit.calls.at(-1).text,'COMMIT');
});
