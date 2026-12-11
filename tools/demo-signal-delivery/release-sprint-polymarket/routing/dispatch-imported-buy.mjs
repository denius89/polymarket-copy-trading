import { inLedgerTransaction, withLedger } from './with-ledger.mjs';

export async function stageVerifiedImportedBuy(issuerRoute, ticket) {
  if (issuerRoute.ledgerId !== ticket.ledgerId) throw new Error('Assigned quote ledger differs');
  await withLedger(issuerRoute, ticket.sessionId, ticket.ownerId, true,
    client => client.query('SELECT pm_route.stage_imported_buy($1::jsonb)', [ticket]));
}

export async function dispatchHeldImportedBuy(writerRoute, held, bookGuard, acknowledge) {
  const {ledgerId,sessionId,ownerId,executionKey,settleId}=held;
  if (writerRoute.ledgerId!==ledgerId || typeof bookGuard?.hold!=='function' ||
      typeof bookGuard.check!=='function' || typeof acknowledge!=='function') {
    throw new Error('Verified held delivery required');
  }
  const scope={ledgerId,sessionId,ownerId};
  const verified=receipt => receipt?.sessionId===sessionId && receipt.commandId===settleId &&
    receipt.kind==='settle' && typeof receipt.executionId==='string';

  const lookup=()=>withLedger(writerRoute,sessionId,ownerId,false,async client=>{
    const {rows}=await client.query('SELECT pm_route.imported_buy_receipt($1::jsonb,$2,$3::jsonb) AS receipt',[scope,executionKey,held]);
    if (rows.length!==1 || (rows[0].receipt!==null && !verified(rows[0].receipt)))
      throw new Error('Assigned ledger returned a conflicting purchase receipt');
    return rows[0].receipt;
  });

  let receipt=await lookup();
  if (!receipt) {
    // hold() must keep the original book broker fence across the database COMMIT.
    // If COMMIT loses its response, the held job is retried by exact identity.
    await bookGuard.hold(()=>withLedger(writerRoute,sessionId,ownerId,true,async client=>{
      const {rows}=await client.query('SELECT pm_route.apply_imported_buy($1::jsonb,$2,$3::jsonb) AS receipt',
        [scope,executionKey,held]);
      if (rows.length!==1 || !verified(rows[0].receipt)) throw new Error('Invalid purchase receipt before commit');
      await bookGuard.check();
      const lastPossibleCommit=Math.min(held.expiresAtMs,held.signalAtMs+30000,held.sourceAtMs+2000,held.receivedAtMs+2000);
      if (!Number.isSafeInteger(lastPossibleCommit) || Date.now()+25>=lastPossibleCommit)
        throw new Error('Book expired before commit');
    }));
    receipt=await lookup();
    if (!receipt) throw new Error('Committed purchase not yet reconciled');
  }
  await acknowledge(held,receipt);
  return receipt;
}

/** The issuer calls this after accepting the canonical quote and keeping the book fence. */
export async function holdVerifiedImportedBuy(coordinator, ticket) {
  return inLedgerTransaction(coordinator,true,async client=>{
    const {rows}=await client.query('SELECT pm_route.hold_imported_buy($1::jsonb) AS ticket',[ticket]);
    if (rows.length!==1 || rows[0].ticket?.executionKey!==ticket.executionKey ||
        rows[0].ticket?.sessionId!==ticket.sessionId || rows[0].ticket?.ledgerId!==ticket.ledgerId ||
        rows[0].ticket?.lease!==ticket.lease) {
      throw new Error('Coordinator returned a different held quote');
    }
    return rows[0].ticket;
  });
}

export function acknowledgeImportedBuy(coordinator, held, receipt) {
  return inLedgerTransaction(coordinator,true,
    client=>client.query('SELECT pm_route.ack_imported_buy($1::jsonb,$2::jsonb)',[held,receipt]));
}

// Read only after both hold transactions have committed in the coordinator.
export function readHeldImportedBuyPair(coordinator, signalId, first, second) {
  return inLedgerTransaction(coordinator,false,async client=>{
    const {rows}=await client.query('SELECT pm_route.read_held_buy_pair($1::bigint,$2::uuid,$3::uuid) AS pair',
      [signalId,first,second]);
    const pair=rows[0]?.pair;
    if (rows.length!==1 || !Array.isArray(pair) || pair.length!==2 ||
        !pair.some(ticket=>ticket.sessionId===first) || !pair.some(ticket=>ticket.sessionId===second) ||
        pair[0].bookRef!==pair[1].bookRef || pair[0].bookDigest!==pair[1].bookDigest ||
        pair[0].sourceAtMs!==pair[1].sourceAtMs || pair[0].receivedAtMs!==pair[1].receivedAtMs) {
      throw new Error('Both sessions must hold the same verified book');
    }
    return pair;
  });
}
