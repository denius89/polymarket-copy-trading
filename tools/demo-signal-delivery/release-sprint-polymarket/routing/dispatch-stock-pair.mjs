import { inLedgerTransaction } from './with-ledger.mjs';
import {
  acknowledgeImportedBuy,
  dispatchHeldImportedBuy,
  holdVerifiedImportedBuy,
  readHeldImportedBuyPair,
  stageVerifiedImportedBuy,
} from './dispatch-imported-buy.mjs';

/** Pull a committed quote from the stock verifier using its scope-specific login. */
async function readVerifiedQuote(delivery) {
  const {source, sessionId, signalId, executionKey, lease, marketBinding}=delivery;
  return inLedgerTransaction(source,false,async client=>{
    const {rows}=await client.query(
      'SELECT pm_route.export_stock_buy($1::uuid,$2::bigint,$3,$4::uuid,$5::jsonb) AS ticket',
      [sessionId,signalId,executionKey,lease,marketBinding],
    );
    const ticket=rows[0]?.ticket;
    if (rows.length!==1 || ticket?.sessionId!==sessionId || ticket?.signalId!==String(signalId) ||
        ticket?.executionKey!==executionKey || ticket?.lease!==lease || ticket.generation!==0) {
      throw new Error('Stock issuer did not return the exact committed quote');
    }
    return ticket;
  });
}

/** Called by the coordinator after its existing quote validation, before either write. */
export async function dispatchStockVerifiedPair(coordinator, deliveries) {
  if (deliveries.length!==2 || deliveries[0].sessionId===deliveries[1].sessionId ||
      String(deliveries[0].signalId)!==String(deliveries[1].signalId)) {
    throw new Error('Two distinct sessions on the same verified signal are required');
  }
  const tickets=await Promise.all(deliveries.map(readVerifiedQuote));
  const [first,second]=tickets;
  if (first.bookDigest!==second.bookDigest || first.bookRef!==second.bookRef ||
      first.sourceAtMs!==second.sourceAtMs || first.receivedAtMs!==second.receivedAtMs ||
      first.sourceKey!==second.sourceKey || first.executionKey!==second.executionKey ||
      first.ledgerId===second.ledgerId || deliveries.some((delivery,index)=>
        delivery.issuer.ledgerId!==tickets[index].ledgerId || delivery.writer.ledgerId!==tickets[index].ledgerId)) {
    throw new Error('The pair does not have one book and two assigned ledgers');
  }
  // Serialize the short coordinator reservations. No database lock is kept
  // open while connecting to the individual ledgers or waiting for the fence.
  for (const ticket of tickets) await holdVerifiedImportedBuy(coordinator,ticket);
  const held=await readHeldImportedBuyPair(coordinator,first.signalId,first.sessionId,second.sessionId);
  await Promise.all(deliveries.map((delivery,index)=>stageVerifiedImportedBuy(delivery.issuer,tickets[index])));
  const acknowledge=(ticket,receipt)=>acknowledgeImportedBuy(coordinator,ticket,receipt);
  return Promise.allSettled(deliveries.map(delivery=>dispatchHeldImportedBuy(
    delivery.writer,held.find(ticket=>ticket.sessionId===delivery.sessionId),delivery.bookGuard,acknowledge)));
}
