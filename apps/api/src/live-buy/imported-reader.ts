import { exactObject, positiveVersion, uuid } from '../http/input.ts';
import { StorageRecordUnavailable } from '../storage/transaction.ts';
import { decodeSession, timestamp } from '../paper/responses.ts';
import type { ActivityRequest } from '../activity-live/reader.ts';
import { decodeCoreState } from './core-adapter.mjs';
import { decodeBuySessionReply } from './reader.ts';

const recordUnavailable = (): never => { throw new StorageRecordUnavailable(); };
const sequence = (value:unknown): value is string => value === '0' || positiveVersion(value);

export function readImportedSession(value:unknown, base:unknown, sid:string): Record<string,unknown> {
  const opening = decodeSession(base,sid).session;
  if (!opening) return recordUnavailable();
  try {
    const v = exactObject(value,['http','sessionId','initialSnapshotId','settingsId','receiptId','financial','asOf','dailyContext']);
    if (v.http!==200 || v.sessionId!==sid || v.initialSnapshotId!==opening.financialSnapshot.snapshotId ||
        v.settingsId!==opening.settings.settingsRevisionId || v.receiptId!==opening.settings.commandReceiptId ||
        !timestamp(v.asOf)) return recordUnavailable();
    const financial = decodeCoreState(v.financial,sid);
    if (financial.version==='1') {
      if (financial.snapshotId!==v.initialSnapshotId || financial.cash.n!==opening.settings.budget.n ||
          financial.cash.d!==opening.settings.budget.d || financial.reservedCash.n!=='0' ||
          financial.cashExpenses.n!=='0' || financial.positions.length) return recordUnavailable();
      return {session:opening};
    }
    const version=financial.version;
    const context={summary:{...opening.summary,controlState:'paper_copying',contentState:'HAS_ACTIVITY',
      coverageState:'trade_data_unvalued',sessionVersion:version,snapshotVersion:version,asOf:v.asOf,updatedAt:v.asOf},
      settings:opening.settings};
    const adapted=decodeBuySessionReply({http:200,schemaVersion:financial.schemaVersion==='paper-buy-core-state-v3'
      ?'live-buy-session-v3':'live-buy-session-v1',sessionId:sid,sessionVersion:version,snapshotId:financial.snapshotId,
      snapshotVersion:version,ledgerSequence:version,asOf:v.asOf,ianaTimezone:opening.summary.ianaTimezone,
      financial,valuation:{status:'unavailable'},context,dailyContext:v.dailyContext},sid);
    if (!adapted) return recordUnavailable();
    return {session:adapted};
  } catch {
    return recordUnavailable();
  }
}

export function readImportedActivity(value:unknown, request:ActivityRequest): Record<string,unknown> {
  try {
    const v=exactObject(value,['http','schemaVersion','sessionId','items','page']);
    if (v.http!==200 || v.schemaVersion!=='paper-imported-buy-activity-v1' || v.sessionId!==request.sessionId ||
        !Array.isArray(v.items) || v.items.length>request.limit) return recordUnavailable();
    const page=exactObject(v.page,['afterSequence','nextAfterSequence','highWatermark','hasMore']);
    if (!sequence(page.afterSequence)||!sequence(page.nextAfterSequence)||!sequence(page.highWatermark)) return recordUnavailable();
    const after=BigInt(page.afterSequence), high=BigInt(page.highWatermark), end=BigInt(page.nextAfterSequence);
    const limit=BigInt(request.limit);
    const expected=request.afterSequence==='latest'?(high>limit?high-limit:0n):BigInt(request.afterSequence);
    if (after!==expected || high<after || end!==(high-after<limit?high:after+limit) ||
        end-after!==BigInt(v.items.length) || page.hasMore!==(end<high)) return recordUnavailable();
    const executionIds=new Set<string>();
    const items=v.items.map((row,index)=>{
      const item=exactObject(row,['executionId','sequence','settledAt']);
      if(!uuid(item.executionId) || executionIds.has(item.executionId) ||
         item.sequence!==String(after+BigInt(index)+1n) || !timestamp(item.settledAt)) return recordUnavailable();
      executionIds.add(item.executionId);
      return item;
    });
    return {schemaVersion:v.schemaVersion,sessionId:v.sessionId,items,page};
  } catch {
    return recordUnavailable();
  }
}
