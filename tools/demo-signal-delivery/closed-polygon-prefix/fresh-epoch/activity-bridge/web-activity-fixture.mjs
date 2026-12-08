import assert from 'node:assert/strict';
import {closedPairAccountView, decodeClosedPairRecent, isClosedPairSession, unarchivedPurchases} from './src/closedPairRecent.ts';

const sessionId='2d3c94e5-31f0-42fb-a93e-0b822f602cc1';
const otherSessionId='a43fb6ea-3855-4dc2-a43e-dfabad9887f1';
const executionId='33333333-3333-4333-8333-333333333333';
const nextExecutionId='55555555-5555-4555-8555-555555555555';
const amount={n:'1',d:'1'};
const item={
  kind:'virtual_purchase',venue:'polymarket',executionId,settledAt:'2026-12-08T12:00:00.000Z',
  snapshotId:'44444444-4444-4444-8444-444444444444',snapshotVersion:'8',tokenId:'42',
  conditionId:'0x'+'0'.repeat(64),marketTitle:'Market',outcome:'Yes',
  quantity:amount,notional:amount,cashFee:amount,quantityFee:amount,cashDebited:{n:'2',d:'1'},unit:'virtual_USD',
};
const following={...item,executionId:nextExecutionId};
const account={snapshotId:item.snapshotId,snapshotVersion:'8',cash:{n:'180',d:'1'},
  available:{n:'180',d:'1'},reserved:{n:'0',d:'1'},
  positions:[{conditionId:item.conditionId,tokenId:item.tokenId,quantity:{n:'2',d:'1'}}]};
const response={schemaVersion:'paper-closed-pair-activity-v1',sessionId,account,recentConfirmed:[item,following]};
assert.equal(isClosedPairSession(executionId),false);
assert.deepEqual(decodeClosedPairRecent(response,sessionId),{account,recentConfirmed:[item,following]});
assert.equal(decodeClosedPairRecent({...response,account:{...account,cash:{n:'200',d:'1'}}},sessionId),null);
assert.equal(decodeClosedPairRecent({...response,account:{...account,positions:[...account.positions,...account.positions]}},sessionId),null);
assert.equal(decodeClosedPairRecent(response,otherSessionId),null);
assert.equal(decodeClosedPairRecent({...response,recentConfirmed:[item,item]},sessionId),null);
assert.equal(decodeClosedPairRecent({...response,recentConfirmed:[{...item,cashDebited:{n:'1',d:'0'}}]},sessionId),null);
const fullPosition={...account.positions[0],cost:amount,reserved:amount,marketTitle:'Market',outcome:'Yes'};
const pending={...fullPosition,tokenId:'43',quantity:{n:'0',d:'1'},marketTitle:null,outcome:null};
const full={...response,schemaVersion:'paper-closed-pair-activity-v2',account:{
  ...account,cashExpenses:amount,positions:[fullPosition,pending],
}};
const decoded=decodeClosedPairRecent(full,sessionId);
assert.deepEqual(decoded.account,full.account);
assert.equal(decodeClosedPairRecent({...full,account:{...full.account,positions:[{...fullPosition,outcome:null}]}},sessionId),null);
assert.equal(decodeClosedPairRecent({...full,account:{...full.account,positions:[{...pending,reserved:pending.quantity}]}},sessionId),null);
const accountRead={sessionId,loginId:'login-a',snapshot:decoded};
assert.equal(closedPairAccountView(accountRead,sessionId,'login-a'),accountRead);
assert.equal(closedPairAccountView(accountRead,sessionId,'login-b'),undefined);
assert.equal(closedPairAccountView(accountRead,otherSessionId,'login-a'),undefined);
const existing=[{sequence:'13', decision:{status:'filled',copy:{executionId}}},
  {sequence:'14',decision:{status:'pending'}}];
const before=structuredClone(existing);
assert.deepEqual(unarchivedPurchases(existing,response.recentConfirmed),[following]);
assert.deepEqual(existing,before);
assert.deepEqual(unarchivedPurchases([],response.recentConfirmed),[item,following]);
console.log('Closed UI fixture passed: scoped typed response, mismatch/duplicate rejection, exact archive deduplication, archive sequence unchanged.');
