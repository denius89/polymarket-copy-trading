import { readFile } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';

const venues = ['polymarket', 'limitless'];
const sha = /^[a-f0-9]{40}$/;
const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;

function sameScopedSession(proof) {
  return uuid.test(proof?.startedSessionId ?? '') &&
    proof.resumedSessionId === proof.startedSessionId &&
    proof.purchaseSessionId === proof.startedSessionId;
}

function purchaseCheck(venue, proof) {
  if (proof?.status === 'failed') return 'failed';
  if (proof?.status !== 'passed') return 'open';
  const restored = proof.restoredArchive;
  const receipt = proof.receiptId;
  const valid = sameScopedSession(proof) && proof.freshSignal === true &&
    proof.catalogStart === true && proof.addressStart === true &&
    proof.closedBrowser === true && proof.activityBuys === 1 &&
    proof.openPositions === 1 && proof.cashDebits === 1 &&
    proof.balanceMatches === true && uuid.test(receipt ?? '') &&
    proof.replayReceiptId === receipt && restored?.receiptId === receipt &&
    restored?.cashDebits === 1 && restored?.hadNoGap === true &&
    Number.isFinite(proof.signalToDebitMs) && proof.signalToDebitMs >= 0 &&
    (venue === 'polymarket'
      ? proof.signalToDebitMs <= 30_000 && Number.isFinite(proof.bookAtDebitMs) &&
        proof.bookAtDebitMs >= 0 && proof.bookAtDebitMs <= 2_000
      : proof.confirmedBase === true && proof.reorgLeavesNoDebit === true);
  return valid ? 'passed' : 'failed';
}

function capacityCheck(capacity, candidate) {
  if (capacity?.status === 'failed') return 'failed';
  if (capacity?.status !== 'passed') return 'open';
  const valid = capacity.candidate === candidate && capacity.profile === 'oracle' &&
    capacity.lateDebits === 0 && capacity.duplicateDebits === 0 && Array.isArray(capacity.waves) &&
    [100, 1_000].every(size => {
      const waves = capacity.waves?.filter(wave => wave.subscribers === size);
      return Array.isArray(waves) && waves.length >= 2 && waves.every(wave =>
        Number.isSafeInteger(wave.admitted) && wave.admitted === size &&
        Number.isSafeInteger(wave.fills) && wave.fills >= 0 && wave.fills <= wave.admitted &&
        (size !== 100 || wave.fills === wave.admitted) &&
        Number.isFinite(wave.p95CommitMs) && wave.p95CommitMs >= 0 &&
        wave.p95CommitMs <= 30_000);
    });
  return valid ? 'passed' : 'failed';
}

export function checkReadiness(evidence) {
  if (!sha.test(evidence?.candidate ?? '') || !sha.test(evidence?.base ?? '')) {
    throw new Error('Provide the Git SHA of the candidate and its base.');
  }
  const checks = Object.fromEntries(venues.map(venue => {
    const proof = evidence.venues?.[venue];
    return [venue, purchaseCheck(venue, proof?.candidate === evidence.candidate ? proof : null)];
  }));
  checks.capacity = capacityCheck(evidence.capacity, evidence.candidate);
  const rollback = evidence.rollback;
  checks.rollback = rollback?.status === 'failed' ? 'failed' : rollback?.status !== 'passed'
    ? 'open'
    : rollback.candidate === evidence.candidate && rollback.restored === true &&
      rollback.sessionsMatch === true && rollback.receiptsMatch === true &&
      rollback.positionsMatch === true && rollback.balancesMatch === true &&
      rollback.cursorsMatch === true ? 'passed' : 'failed';
  return {candidate:evidence.candidate, ready:Object.values(checks).every(status => status === 'passed'), checks};
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (process.argv.length !== 3) throw new Error('Usage: node check-readiness.mjs evidence.json');
  const result = checkReadiness(JSON.parse(await readFile(process.argv[2], 'utf8')));
  console.log(JSON.stringify(result, null, 2));
  process.exitCode = result.ready ? 0 : 1;
}
