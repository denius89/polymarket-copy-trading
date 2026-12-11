"""Read-only depth precheck for the existing one-pin closed ExchangeV3 trial."""
from concurrent.futures import ThreadPoolExecutor
from fractions import Fraction
from hashlib import sha256
import importlib
from inspect import getfile
import json
import os
from pathlib import Path
import runpy
import sys
import time


ROOT = Path(__file__).resolve().parent
TARGET = Path('/run/shadow-pm-pair-1208-b-work/fresh-epoch')
BASE_RUNNER = 'run-closed-exchange-v3-maker-1209.py'
BASE_SHA256 = '5c5c0b300382551f2eda43a172b710adb803cd8a5a159facaf7319e11741b141'
RUNTIME_SHA256 = {
    'book_engine': 'c3340f5f8363776c859a1bbe56b6a6c0f000b492092fd45a5d73988f6c2ed408',
    'hybrid_book': 'ba58c8651a15f1a199b5f0c4f59d49cfdf3660b4530f829848f4b24617050279',
    'market_policy': 'c81c539ae47de4288a8be85d86b999aa498287f80b133e2216401b86e08586a4',
    'personal_source': '4cdd241e13168c8a454a7a8865f9dbd6824687ee6920061387e486b288d548ab',
    'source': '0f7ae168e27e5545a9efe0d11cf802a495599a07f54bc271722d27b53ca06ab2',
}
BOOK_MS = 2_000
BOOK_NS = BOOK_MS * 1_000_000
SIGNAL_MS = 30_000
MIN_PIN_MS = 8_000
DEMO_BUDGET = Fraction(5)


def remaining_ms(item, now_ms):
    elapsed = now_ms - item['occurredMs']
    return SIGNAL_MS - elapsed if elapsed >= 0 else -1


def prescreen_depth(market, policy, baseline, payload, received, *, clock, utc):
    from book_engine import GateSkip, quote, rational
    from hybrid_book import HybridBookGate, snapshot_time

    received_ns, received_ms = received
    source_ms = snapshot_time(payload['timestamp'])

    def fresh():
        return (0 <= received_ms - source_ms <= BOOK_MS
                and 0 <= utc() - source_ms <= BOOK_MS
                and 0 <= clock() - received_ns <= BOOK_NS)

    if not fresh():
        raise GateSkip('PREPIN_BOOK_AGE')
    if (type(baseline['neg_risk']) is not bool or payload.get('neg_risk') is not baseline['neg_risk']
            or baseline.get('version') != 'v2' or payload.get('version') != baseline['version']):
        raise GateSkip('PREPIN_BOOK_PARAMETERS')
    # This gate is a local parser only. Its REST_BASELINE is ineligible for execution.
    # The receipt clock is frozen at the existing adapter's network receive point.
    gate = HybridBookGate(monotonic_ns=lambda: received_ns, utc_ms=lambda: received_ms)
    gate.configure(market, policy, payload)
    book = gate.books.get((market.venue, market.market, market.token))
    if book is None or book.eligible:
        raise GateSkip('PREPIN_BOOK_FORMAT')

    each = quote(book, 'BUY', policy, budget=DEMO_BUDGET)
    if len(each['fills']) != 1:
        raise GateSkip('PREPIN_V3_SINGLE_LEVEL')
    try:
        pair = quote(book, 'BUY', policy, budget=2 * DEMO_BUDGET)
    except GateSkip as error:
        raise GateSkip('PREPIN_PAIR_' + error.reason) from error
    if len(pair['fills']) != 1 or book.asks[0][1] < 2 * rational(each['fills'][0]['quantity']):
        raise GateSkip('PREPIN_PAIR_SINGLE_LEVEL')
    if not fresh():
        raise GateSkip('PREPIN_BOOK_AGE')
    # Deliberately return only telemetry. Neither parsed levels nor a quote can
    # reach the financial broker or be reused after the original signal is pinned.
    return utc() - source_ms


def probe(item, *, clock=time.monotonic_ns, utc=lambda: time.time_ns() // 1_000_000):
    from book_engine import GateSkip
    from exchange_v3 import EXCHANGE_V3
    from hybrid_book import http_book
    from market_policy import prepare_market
    from personal_source import market_binding
    from source import Market

    log = item['log']
    if log['exchange'] != EXCHANGE_V3 or log['side'] != 'BUY':
        raise GateSkip('PREPIN_SIGNAL_IDENTITY')
    binding = market_binding({'outcomeId': log['tokenId'], 'exchange': log['exchange']},
                             1.5, discover=True)
    if binding['protocol'] != 'v2' or binding['tokenId'] != log['tokenId']:
        raise GateSkip('PREPIN_MARKET_IDENTITY')
    market = Market('polymarket', binding['conditionId'], log['tokenId'], log['owner'], binding['slug'])
    (_, _, policy, baseline, exchange), _ = prepare_market(market)
    if exchange != EXCHANGE_V3:
        raise GateSkip('PREPIN_MARKET_IDENTITY')
    if remaining_ms(item, utc()) <= MIN_PIN_MS:
        raise GateSkip('PREPIN_SIGNAL_EXPIRED')
    payload, received = http_book(market, 1.25)
    return prescreen_depth(market, policy, baseline, payload, received, clock=clock, utc=utc)


def confirmed_selection(stock, depth_probe=probe, utc=lambda: time.time_ns() // 1_000_000):
    from book_engine import GateSkip
    from market_policy import FeeEvidenceError
    from resolver import Skip

    stopped = set()

    def select(armed):
        query = stock['candidate_query'](armed, stopped)
        candidates = json.loads(stock['baseline'].psql('BEGIN READ ONLY; '+query+' COMMIT;', timeout=8))
        for item in candidates:
            signal = int(item['id'])
            if signal in stopped:
                continue
            stopped.add(signal)
            if remaining_ms(item, utc()) <= MIN_PIN_MS:
                continue
            try:
                if item['log']['feeRaw'] == '0':
                    with ThreadPoolExecutor(2) as pool:
                        first, second = pool.map(lambda endpoint: stock['receipt'](endpoint, item['log']['transactionHash']),
                                                 stock['ORIGINS'])
                    if first != second:
                        raise GateSkip('PREPIN_MAKER_WITNESS_DISAGREES')
                    stock['verify_maker_metadata'](item['log'], first)
                age = depth_probe(item)
                remaining = remaining_ms(item, utc())
                if remaining <= MIN_PIN_MS:
                    raise GateSkip('PREPIN_SIGNAL_EXPIRED')
            except (Skip, GateSkip, FeeEvidenceError, OSError, ArithmeticError, ValueError, TypeError, KeyError) as error:
                print(json.dumps(dict(stage='closed-v3-depth-refused', signalId=signal,
                                      reason=getattr(error,'reason',type(error).__name__))), flush=True)
                continue
            print(json.dumps(dict(stage='closed-v3-depth-ready', signalId=signal,
                                  sourceBookAgeMs=age, remainingMs=remaining)), flush=True)
            return item
        return None

    return select


def verify_runtime(root):
    base = root / BASE_RUNNER
    if sha256(base.read_bytes()).hexdigest() != BASE_SHA256:
        raise SystemExit('The original closed operator changed')
    for name,digest in RUNTIME_SHA256.items():
        path = Path(getfile(importlib.import_module(name)))
        if sha256(path.read_bytes()).hexdigest() != digest:
            raise SystemExit(f'The reviewed precheck adapter changed: {name}')
    return base


def main():
    if ROOT != TARGET or os.getuid() != 0:
        raise SystemExit('Expected the dedicated Oracle release trial root')
    sys.path.insert(0, str(ROOT / 'overlay'))
    base = verify_runtime(ROOT)
    stock = runpy.run_path(str(base), run_name='original_closed_maker_runner')
    if sys.argv[1:] == ['--verify-precheck-only']:
        psql = stock['baseline'].psql
        if json.loads(psql("BEGIN READ ONLY; SELECT '[{}]'::jsonb; COMMIT;", timeout=8)) != [{}]:
            raise SystemExit('The closed read-only candidate query returned an unexpected result')
        print('Reviewed depth precheck dependencies confirmed. No financial runner invoked.')
        return
    # The original operator still owns the single window, lease, PIN, and workers.
    # runpy returns a copy of the namespace, so update the function's live globals.
    stock['main'].__globals__['confirmed_selection'] = lambda: confirmed_selection(stock)
    stock['main']()


if __name__ == '__main__':
    main()
