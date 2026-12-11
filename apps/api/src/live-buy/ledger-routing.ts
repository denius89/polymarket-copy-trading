import type { Pool } from 'pg';
import { exactObject, uuid } from '../http/input.ts';
import { StorageRecordUnavailable, withPolygonTransaction } from '../storage/transaction.ts';
import type { PolygonTransaction } from '../storage/transaction.ts';
import type { TrustedUserProof } from '../paper/service.ts';

export async function resolveFinancialRoute(
  tx: PolygonTransaction, auth: TrustedUserProof, sessionId: string | null,
) {
  const raw = await tx.call('pm_financial_route_v1', {auth, session_id: sessionId});
  try {
    const route = exactObject(raw, ['http', 'sessionId', 'ownerId', 'ledgerId',
      ...(Object.hasOwn(raw,'imported') ? ['imported'] : [])]);
    if ((route.imported !== undefined && typeof route.imported !== 'boolean') || route.http !== 200 || !uuid(route.ownerId) ||
        (route.sessionId !== null && !uuid(route.sessionId)) ||
        (sessionId !== null && route.sessionId !== sessionId) ||
        (route.ledgerId !== null && (!uuid(route.ledgerId) || !uuid(route.sessionId)))) {
      throw new StorageRecordUnavailable();
    }
    return route.ledgerId === null ? null : {
      sessionId: route.sessionId as string, ownerId: route.ownerId as string, ledgerId: route.ledgerId as string, imported: route.imported === true,
    };
  } catch {
    throw new StorageRecordUnavailable();
  }
}

export function readAssignedLedger<T>(
  pools: ReadonlyMap<string, Pick<Pool, 'connect'>>,
  route: NonNullable<Awaited<ReturnType<typeof resolveFinancialRoute>>>,
  started: number,
  read: (tx: PolygonTransaction, scope: Record<string, string>) => Promise<T>,
): Promise<T> {
  const pool = pools.get(route.ledgerId);
  if (!pool) throw new StorageRecordUnavailable();
  const scope = {ledger_id: route.ledgerId, owner_id: route.ownerId, session_id: route.sessionId};
  return withPolygonTransaction(pool, 'read', tx => read(tx, scope), started, true);
}
