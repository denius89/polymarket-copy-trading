import { CatalogError } from './contracts.ts';
import type { VenueCode } from './contracts.ts';

export interface PublicTraderAddress {
  readonly venueCode: VenueCode;
  readonly requestedAddress: string;
  readonly externalTraderId: string;
  readonly displayName: string | null;
  readonly lastTradeAt: string | null;
}

const walletPattern = /^0x[0-9a-fA-F]{40}$/;
const oldestTimestamp = Date.UTC(2020, 0, 1);
const maximumBody = 128 * 1024;
const maximumCacheEntries = 256;
const maximumPendingLookups = 32;
const cache = new Map<string, { expiresAt: number; profile: PublicTraderAddress | null }>();
interface ProfileRequest {
  controller: AbortController;
  promise: Promise<PublicTraderAddress | null>;
  listeners: number;
}
const pending = new Map<string, ProfileRequest>();
const limitlessTradeStrategies = new Set(['Buy', 'Sell', 'Limit Buy', 'Limit Sell', 'Market Buy', 'Market Sell']);

function unavailable(): never {
  throw new CatalogError('RECORD_UNAVAILABLE');
}

function asRecord(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== 'object' || Array.isArray(value)) unavailable();
  return value as Record<string, unknown>;
}

async function publicJson(url: URL, signal: AbortSignal, allowNotFound = false): Promise<unknown> {
  try {
    const response = await fetch(url, { headers: { accept: 'application/json' }, redirect: 'error', signal });
    if (!response.ok) {
      void response.body?.cancel().catch(() => undefined);
      if (response.status === 404 && allowNotFound) return null;
      unavailable();
    }
    if (!response.body) unavailable();
    const reader = response.body.getReader();
    const decoder = new TextDecoder('utf-8', { fatal: true });
    let received = 0;
    let contents = '';
    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        received += value.byteLength;
        if (received > maximumBody) unavailable();
        contents += decoder.decode(value, { stream: true });
      }
      return JSON.parse(contents + decoder.decode());
    } finally {
      void reader.cancel().catch(() => undefined);
    }
  } catch {
    return unavailable();
  }
}

function publicName(value: unknown): string | null {
  const name = typeof value === 'string' ? value.trim() : '';
  return name.length > 0 && name.length <= 160 && !/[\u0000-\u001f\u007f]/u.test(name) ? name : null;
}

function timestampMs(value: unknown, secondsOnly = false): number | null {
  if (typeof value !== 'number' || !Number.isSafeInteger(value)) return null;
  const ms = secondsOnly || value < 1_000_000_000_000 ? value * 1000 : value;
  return ms >= oldestTimestamp && ms <= Date.now() + 60_000 ? ms : null;
}

function iso(ms: number | null): string | null {
  return ms === null ? null : new Date(ms).toISOString();
}

function result(venueCode: VenueCode, requestedAddress: string, externalTraderId: string,
  displayName: string | null, tradeAt: number | null): PublicTraderAddress {
  return Object.freeze({ venueCode, requestedAddress, externalTraderId, displayName, lastTradeAt: iso(tradeAt) });
}

async function polymarket(requestedAddress: string, signal: AbortSignal): Promise<PublicTraderAddress | null> {
  const gammaUrl = new URL('https://gamma-api.polymarket.com/public-profile');
  gammaUrl.searchParams.set('address', requestedAddress);
  const response = await publicJson(gammaUrl, signal, true);
  const profile = response === null ? null : asRecord(response);
  const proxy = profile?.proxyWallet;
  if (proxy != null && (typeof proxy !== 'string' || !walletPattern.test(proxy))) unavailable();
  const externalTraderId = typeof proxy === 'string' ? proxy.toLowerCase() : requestedAddress;

  const tradesUrl = new URL('https://data-api.polymarket.com/v2/trades');
  tradesUrl.search = new URLSearchParams({ user: externalTraderId, limit: '1', taker_only: 'false' }).toString();
  const trades = asRecord(await publicJson(tradesUrl, signal)).data;
  if (!Array.isArray(trades) || trades.length > 1) unavailable();
  const trade = trades.length ? asRecord(trades[0]) : null;
  if (trade && (typeof trade.proxy_wallet !== 'string' || trade.proxy_wallet.toLowerCase() !== externalTraderId
    || (trade.side !== 'BUY' && trade.side !== 'SELL'))) unavailable();
  if (!proxy && !trade) return null;

  // An unresolved profile wallet does not prove that its name belongs to the trade owner.
  const profileName = proxy ? (profile?.displayUsernamePublic === true ? publicName(profile.name) : null)
    ?? publicName(profile?.pseudonym) : null;
  return result('polymarket', requestedAddress, externalTraderId,
    profileName ?? publicName(trade?.pseudonym), timestampMs(trade?.timestamp, true));
}

async function limitless(address: string, signal: AbortSignal): Promise<PublicTraderAddress | null> {
  const url = new URL(`https://api.limitless.exchange/portfolio/${address}/history?limit=20`);
  const response = await publicJson(url, signal, true);
  if (response === null) return null;
  const entries = asRecord(response).data;
  if (!Array.isArray(entries) || entries.length > 20) unavailable();
  if (entries.length === 0) return null;
  let latest: number | null = null;
  for (const entry of entries) {
    const row = asRecord(entry);
    if (typeof row.strategy !== 'string' || !limitlessTradeStrategies.has(row.strategy)) continue;
    const at = timestampMs(row.blockTimestamp);
    if (at !== null && (latest === null || at > latest)) latest = at;
  }
  return result('limitless', address, address, null, latest);
}

async function waitForProfile(key: string, request: ProfileRequest, signal?: AbortSignal) {
  request.listeners++;
  let abort: (() => void) | undefined;
  try {
    if (!signal) return await request.promise;
    const cancelled = new Promise<never>((_, reject) => {
      abort = () => reject(new CatalogError('RECORD_UNAVAILABLE'));
      if (signal.aborted) abort();
      else signal.addEventListener('abort', abort, { once: true });
    });
    const profile = await Promise.race([request.promise, cancelled]);
    if (signal.aborted) unavailable();
    return profile;
  } finally {
    if (abort) signal?.removeEventListener('abort', abort);
    request.listeners--;
    if (request.listeners === 0 && pending.get(key) === request) {
      pending.delete(key);
      request.controller.abort();
    }
  }
}

/** Public discovery provides no paper-start approval or private account data. */
export async function discoverTraderAddress(venueCode: VenueCode, externalTraderId: string,
  signal?: AbortSignal): Promise<PublicTraderAddress | null> {
  if ((venueCode !== 'polymarket' && venueCode !== 'limitless') || typeof externalTraderId !== 'string'
    || !walletPattern.test(externalTraderId)) throw new CatalogError('INVALID_REQUEST');
  if (signal?.aborted) unavailable();
  const address = externalTraderId.toLowerCase();
  const key = `${venueCode}:${address}`;
  const cached = cache.get(key);
  if (cached && cached.expiresAt > Date.now()) return cached.profile;
  cache.delete(key);

  const existing = pending.get(key);
  if (existing) return waitForProfile(key, existing, signal);
  if (pending.size >= maximumPendingLookups) unavailable();

  const controller = new AbortController();
  const requestSignal = AbortSignal.any([controller.signal, AbortSignal.timeout(4_000)]);
  const lookup = venueCode === 'polymarket' ? polymarket : limitless;
  const request: ProfileRequest = {
    controller,
    listeners: 0,
    promise: lookup(address, requestSignal).then(profile => {
      if (requestSignal.aborted) unavailable();
      cache.set(key, { expiresAt: Date.now() + (profile ? 60_000 : 20_000), profile });
      if (cache.size > maximumCacheEntries) {
        const oldest = cache.keys().next();
        if (!oldest.done) cache.delete(oldest.value);
      }
      return profile;
    }).finally(() => {
      if (pending.get(key) === request) pending.delete(key);
    }),
  };
  pending.set(key, request);
  return waitForProfile(key, request, signal);
}
