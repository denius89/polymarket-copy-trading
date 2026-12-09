import assert from 'node:assert/strict';
import { test } from 'node:test';
import { discoverTraderAddress } from '../src/catalog/address-discovery.ts';

const wallet = (digit) => `0x${digit.repeat(40)}`;
const timestamp = 1_710_000_000;
const lastTradeAt = new Date(timestamp * 1000).toISOString();

test('Polymarket uses the canonical wallet and returns only public identity fields', async (t) => {
  const fetch = t.mock.method(globalThis, 'fetch', async (url) => {
    if (url.hostname === 'gamma-api.polymarket.com') {
      assert.equal(url.pathname, '/public-profile');
      assert.equal(url.searchParams.get('address'), wallet('a'));
      return Response.json({ proxyWallet: wallet('B'), name: 'Private Name', pseudonym: 'Public Alias' });
    }
    assert.equal(url.origin + url.pathname, 'https://data-api.polymarket.com/v2/trades');
    assert.equal(url.searchParams.get('user'), wallet('b'));
    assert.equal(url.searchParams.get('taker_only'), 'false');
    return Response.json({ data: [{ proxy_wallet: wallet('B'), side: 'SELL', timestamp }] });
  });
  const profile = {
    venueCode: 'polymarket', requestedAddress: wallet('a'), externalTraderId: wallet('b'),
    displayName: 'Public Alias', lastTradeAt,
  };
  assert.deepEqual(await discoverTraderAddress('polymarket', wallet('A')), profile);
  assert.deepEqual(await discoverTraderAddress('polymarket', wallet('a')), profile);
  assert.equal(fetch.mock.callCount(), 2);
});

test('Polymarket distinguishes mismatched upstream data from no public trade and retries after errors', async (t) => {
  const fetch = t.mock.method(globalThis, 'fetch', async (url) => {
    if (url.hostname === 'gamma-api.polymarket.com') return new Response(null, { status: 404 });
    return Response.json({ data: fetch.mock.callCount() === 1
      ? [{ proxy_wallet: wallet('d'), side: 'BUY', timestamp }] : [] });
  });
  await assert.rejects(discoverTraderAddress('polymarket', 'invalid address'), { reasonCode: 'INVALID_REQUEST' });
  assert.equal(fetch.mock.callCount(), 0);
  await assert.rejects(discoverTraderAddress('polymarket', wallet('c')), { reasonCode: 'RECORD_UNAVAILABLE' });
  assert.equal(await discoverTraderAddress('polymarket', wallet('c')), null);
  assert.equal(await discoverTraderAddress('polymarket', wallet('C')), null);
  assert.equal(fetch.mock.callCount(), 4);
});

test('Limitless derives last trade from buys or sells and excludes newer non-trade activity', async (t) => {
  t.mock.method(globalThis, 'fetch', async (url) => {
    assert.equal(url.origin + url.pathname, `https://api.limitless.exchange/portfolio/${wallet('e')}/history`);
    assert.equal(url.searchParams.get('limit'), '20');
    return Response.json({ data: [
      { strategy: 'Split', blockTimestamp: timestamp + 20 },
      { strategy: 'Limit Buy', blockTimestamp: (timestamp - 10) * 1000 },
      { strategy: 'Market Sell', blockTimestamp: timestamp },
    ] });
  });
  assert.deepEqual(await discoverTraderAddress('limitless', wallet('E')), {
    venueCode: 'limitless', requestedAddress: wallet('e'), externalTraderId: wallet('e'),
    displayName: null, lastTradeAt,
  });
});

test('simultaneous address lookups share a request and cancel independently', async (t) => {
  const response = Promise.withResolvers();
  const fetch = t.mock.method(globalThis, 'fetch', () => response.promise);
  const controller = new AbortController();
  const first = discoverTraderAddress('limitless', wallet('f'), controller.signal);
  const second = discoverTraderAddress('limitless', wallet('F'));
  controller.abort();
  await assert.rejects(first, { reasonCode: 'RECORD_UNAVAILABLE' });
  assert.equal(fetch.mock.callCount(), 1);
  assert.equal(fetch.mock.calls[0].arguments[1].signal.aborted, false);
  response.resolve(Response.json({ data: [{ strategy: 'Buy', blockTimestamp: timestamp }] }));
  assert.equal((await second).lastTradeAt, lastTradeAt);
  assert.equal((await discoverTraderAddress('limitless', wallet('f'))).lastTradeAt, lastTradeAt);
  assert.equal(fetch.mock.callCount(), 1);
});
