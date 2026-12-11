/** Resolve only identities received from trusted Auth, broker or archive state. */
export async function resolveLedger(registry, ledgerPools, sessionId, ownerId) {
  const { rows } = await registry.query(
    'SELECT pm_route.lookup($1::uuid, $2::uuid) AS ledger_id',
    [sessionId, ownerId],
  );
  const ledgerId = rows[0]?.ledger_id;
  if (rows.length !== 1 || typeof ledgerId !== 'string' || !ledgerPools.has(ledgerId)) {
    throw new Error('Assigned Polymarket ledger is unavailable');
  }
  return { ledgerId, pool: ledgerPools.get(ledgerId) };
}

/** Run the identity check on the same connection and in the same transaction as work. */
export async function assertLedger(client, route, sessionId, ownerId) {
  const { rows } = await client.query(
    'SELECT pm_route.matches($1::uuid, $2::uuid, $3::uuid) AS matched',
    [route.ledgerId, sessionId, ownerId],
  );
  if (rows.length !== 1 || rows[0].matched !== true) {
    throw new Error('Assigned Polymarket ledger identity mismatch');
  }
}

export async function withLedger(route, sessionId, ownerId, write, work) {
  const client = await route.pool.connect();
  let completed = false;
  try {
    await client.query(write ? 'BEGIN ISOLATION LEVEL SERIALIZABLE' : 'BEGIN ISOLATION LEVEL SERIALIZABLE READ ONLY');
    await assertLedger(client, route, sessionId, ownerId);
    const result = await work(client);
    await client.query('COMMIT');
    completed = true;
    return result;
  } finally {
    client.release(!completed);
  }
}
