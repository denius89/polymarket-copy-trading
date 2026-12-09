const states = ['pending', 'confirmed', 'reverted'] as const;
type BuyState = (typeof states)[number];

export interface LimitlessPosition {
  marketId: string;
  outcomeId: string;
  marketTitle: string;
  outcomeTitle: string;
  pendingQuantityMicros: string;
  confirmedQuantityMicros: string;
  confirmedCostMicros: string;
  confirmedFeeMicros: string;
}

export interface LimitlessActivity {
  id: string;
  side: 'BUY';
  state: BuyState;
  marketId: string;
  outcomeId: string;
  marketTitle: string;
  outcomeTitle: string;
  quantityMicros: string;
  grossMicros: string;
  feeMicros: string;
  debitMicros: string;
  at: string;
  transactionHash: string;
}

export const limitlessSkipReasons = [
  'order_book_unavailable', 'order_book_stale', 'book_clock_unproven', 'insufficient_liquidity',
  'market_expired', 'copy_limits', 'fee_unavailable', 'signal_expired', 'execution_unavailable',
] as const;
export type LimitlessSkipReason = typeof limitlessSkipReasons[number];
/** Confirmed source BUY that was not executed. No amount, position or reserve is implied. */
export interface LimitlessSkippedActivity {
  id: string;
  marketId: string;
  outcomeId: string;
  marketTitle: string;
  outcomeTitle: string;
  reason: LimitlessSkipReason;
  at: string;
  transactionHash: string;
}

export interface LimitlessBuySnapshot {
  http: 200;
  schemaVersion: 'limitless-buy-snapshot-v1' | 'limitless-buy-snapshot-v2';
  sessionId: string;
  revision: string;
  balance: { openingMicros: string; reservedMicros: string; availableMicros: string; debitedMicros: string };
  positions: LimitlessPosition[];
  activity: LimitlessActivity[];
  skippedActivity?: LimitlessSkippedActivity[];
}

const object = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === 'object' && !Array.isArray(value);
const exact = (value: unknown, keys: string): value is Record<string, unknown> =>
  object(value) && Object.keys(value).sort().join(' ') === keys.split(' ').sort().join(' ');
const uint = (value: unknown): value is string =>
  typeof value === 'string' && /^(0|[1-9][0-9]{0,23})$/.test(value);
const text = (value: unknown, limit: number): value is string =>
  typeof value === 'string' && value.length > 0 && value.length <= limit && !/[\u0000-\u001f\u007f]/.test(value);
const uuid = (value: unknown): value is string =>
  typeof value === 'string' && /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(value);
const instant = (value: unknown): value is string =>
  typeof value === 'string' && /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/.test(value) &&
  Number.isFinite(Date.parse(value)) && new Date(value).toISOString() === value;
const metadata = (row: Record<string, unknown>) =>
  typeof row.marketId === 'string' && /^0x[0-9a-f]{64}$/.test(row.marketId) &&
  typeof row.outcomeId === 'string' && /^[1-9][0-9]{0,77}$/.test(row.outcomeId) &&
  BigInt(row.outcomeId) < (1n << 256n) &&
  text(row.marketTitle, 1000) && text(row.outcomeTitle, 256);

/** This wire is additive to Q04. A missing linked snapshot can never impersonate a balance. */
export function decodeLimitlessBuySnapshot(value: unknown, expectedSessionId: string): LimitlessBuySnapshot | null {
  const v2 = object(value) && value.schemaVersion === 'limitless-buy-snapshot-v2';
  if (!exact(value, 'http schemaVersion sessionId revision balance positions activity' + (v2 ? ' skippedActivity' : '')) || value.http !== 200 ||
      !['limitless-buy-snapshot-v1','limitless-buy-snapshot-v2'].includes(value.schemaVersion as string) || !uuid(value.sessionId) ||
      value.sessionId !== expectedSessionId || !uint(value.revision)) return null;

  const b = value.balance;
  if (!exact(b, 'openingMicros reservedMicros availableMicros debitedMicros') ||
      !uint(b.openingMicros) || !uint(b.reservedMicros) || !uint(b.availableMicros) || !uint(b.debitedMicros) ||
      BigInt(b.openingMicros) !== BigInt(b.reservedMicros) + BigInt(b.availableMicros) + BigInt(b.debitedMicros)) return null;

  const positions: LimitlessPosition[] = [];
  const markets = new Set<string>();
  let closedBookCost = 0n;
  if (!Array.isArray(value.positions) || value.positions.length > 10_000) return null;
  for (const row of value.positions) {
    if (!exact(row, 'marketId outcomeId marketTitle outcomeTitle pendingQuantityMicros confirmedQuantityMicros confirmedCostMicros confirmedFeeMicros') ||
        !metadata(row) || !uint(row.pendingQuantityMicros) || !uint(row.confirmedQuantityMicros) ||
        !uint(row.confirmedCostMicros) || !uint(row.confirmedFeeMicros)) return null;
    if (row.confirmedQuantityMicros === '0'
      ? row.confirmedCostMicros !== '0' || row.confirmedFeeMicros !== '0' || row.pendingQuantityMicros === '0'
      : row.confirmedCostMicros === '0') return null;
    const market = JSON.stringify([row.marketId, row.outcomeId]);
    if (markets.has(market)) return null;
    markets.add(market);
    closedBookCost += BigInt(row.confirmedCostMicros) + BigInt(row.confirmedFeeMicros);
    positions.push(row as unknown as LimitlessPosition);
  }
  if (closedBookCost !== BigInt(b.debitedMicros)) return null;

  const activity: LimitlessActivity[] = [];
  const activityIds = new Set<string>();
  if (!Array.isArray(value.activity) || value.activity.length > 100) return null;
  for (const row of value.activity) {
    if (!exact(row, 'id side state marketId outcomeId marketTitle outcomeTitle quantityMicros grossMicros feeMicros debitMicros at transactionHash') ||
        typeof row.id !== 'string' || !/^buy:[0-9a-f]{64}$/.test(row.id) || activityIds.has(row.id) || row.side !== 'BUY' ||
        !states.some(state => state === row.state) || !metadata(row) || !instant(row.at) ||
        !uint(row.quantityMicros) || !uint(row.grossMicros) || !uint(row.feeMicros) || !uint(row.debitMicros) ||
        typeof row.transactionHash !== 'string' || !/^0x[0-9a-f]{64}$/.test(row.transactionHash) ||
        row.quantityMicros === '0' || row.grossMicros === '0' ||
        BigInt(row.debitMicros) !== BigInt(row.grossMicros) + BigInt(row.feeMicros)) return null;
    activityIds.add(row.id);
    activity.push(row as unknown as LimitlessActivity);
  }
  const skippedActivity: LimitlessSkippedActivity[] = [];
  const skipIds = new Set<string>();
  if (v2) {
    if (!Array.isArray(value.skippedActivity) || value.skippedActivity.length > 100) return null;
    for (const row of value.skippedActivity) {
      if (!exact(row, 'id marketId outcomeId marketTitle outcomeTitle reason at transactionHash') ||
          typeof row.id !== 'string' || !/^skip:[0-9a-f]{64}$/.test(row.id) || skipIds.has(row.id) ||
          !metadata(row) || !instant(row.at) || !limitlessSkipReasons.some(reason => reason === row.reason) ||
          typeof row.transactionHash !== 'string' || !/^0x[0-9a-f]{64}$/.test(row.transactionHash)) return null;
      skipIds.add(row.id);
      skippedActivity.push(row as unknown as LimitlessSkippedActivity);
    }
  }
  return {
    http: 200, schemaVersion: v2 ? 'limitless-buy-snapshot-v2' : 'limitless-buy-snapshot-v1', sessionId: expectedSessionId, revision: value.revision,
    balance: {openingMicros:b.openingMicros,reservedMicros:b.reservedMicros,availableMicros:b.availableMicros,debitedMicros:b.debitedMicros},
    positions, activity, ...(v2 ? {skippedActivity} : {}),
  };
}
