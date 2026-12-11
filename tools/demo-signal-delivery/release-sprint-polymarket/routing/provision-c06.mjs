import { inLedgerTransaction } from './with-ledger.mjs';

/** Called by the closed operator service, not by the browser or a venue worker. */
export async function provisionC06(control, ledgerPools, requestId) {
  const seed = await inLedgerTransaction(control, true, async client => {
    const { rows } = await client.query('SELECT pm_route.export_c06_finance($1::uuid) AS seed', [requestId]);
    const opening = rows[0]?.seed;
    if (rows.length !== 1 || opening?.requestId !== requestId || !ledgerPools.has(opening.ledgerId)) {
      throw new Error('Assigned C06 opening record is unavailable');
    }
    return opening;
  });

  // A failure after the export commit leaves the session reserved for this
  // ledger. Retry by the original C06 request, never by creating a new C06.
  return inLedgerTransaction(ledgerPools.get(seed.ledgerId), true, async client => {
    const { rows } = await client.query('SELECT pm_route.import_c06_finance($1::jsonb) AS receipt', [seed]);
    const receipt = rows[0]?.receipt;
    if (rows.length !== 1 || receipt?.sessionId !== seed.sessionId ||
        receipt.ledgerId !== seed.ledgerId || receipt.receiptId !== seed.receiptId ||
        receipt.snapshotId !== seed.snapshotId || receipt.openingCash?.n !== seed.budget.n ||
        receipt.openingCash?.d !== seed.budget.d) {
      throw new Error('Imported C06 opening record does not match the reserved route');
    }
    await client.query('SET CONSTRAINTS ALL IMMEDIATE');
    return receipt;
  });
}
