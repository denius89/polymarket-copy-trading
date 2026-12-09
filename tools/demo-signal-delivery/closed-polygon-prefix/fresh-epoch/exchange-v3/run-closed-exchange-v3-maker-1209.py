"""Run the existing one-pin closed trial with a witnessed ExchangeV3 maker source."""
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
import os
from pathlib import Path
import runpy
import sys
import time
from types import SimpleNamespace
from urllib.request import build_opener, HTTPRedirectHandler, ProxyHandler, Request

import baseline_one_signal_verified_reader as baseline

ROOT = Path(__file__).resolve().parent
ORIGINS = ('https://polygon-bor-rpc.publicnode.com', 'https://polygon.drpc.org')
MIN_PIN_BUDGET = 8.0
MAX_RECEIPT_BYTES = 2_000_000
TARGET = Path('/run/shadow-pm-pair-1208-b-work/fresh-epoch')


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *_args, **_kwargs):
        return None


def receipt(endpoint, tx):
    body = json.dumps(dict(jsonrpc='2.0', id=1, method='eth_getTransactionReceipt', params=[tx])).encode()
    request = Request(endpoint, body, {'Content-Type': 'application/json', 'Accept': 'application/json',
                                     'User-Agent': 'Shadow-closed-pair-read-only/1'})
    with build_opener(ProxyHandler({}), NoRedirect()).open(request, timeout=1.5) as response:
        raw = response.read(MAX_RECEIPT_BYTES + 1)
    if len(raw) > MAX_RECEIPT_BYTES:
        raise ValueError('ExchangeV3 receipt exceeds the witness limit')
    result = json.loads(raw)
    if result.get('id') != 1 or 'error' in result or not isinstance(result.get('result'), dict):
        raise ValueError('Invalid ExchangeV3 receipt witness')
    return result['result']


def verify_maker_metadata(log, verified_receipt):
    from direct_polygon_buy import match_fill
    from exchange_v3 import EXCHANGE_V3, positions_for
    from market_policy import verify_v3_maker_source_fee
    from resolver import sha

    position = positions_for(log['tokenId'])
    market, _ = position
    match = match_fill(log, verified_receipt, market)
    proof = dict(receipt=verified_receipt,
                 marketBinding=dict(protocol='v2', conditionId=market, tokenId=log['tokenId']))
    resolved = SimpleNamespace(event={'venueReceipt': {'match': match, 'evidenceRef': sha(proof)}},
                               evidence=proof)
    policy = dict(feeRate='0.05', feeModel='polymarket-v2-single-match', feeRounding='floor-5dp', evidenceRef=[])
    verify_v3_maker_source_fee(resolved, policy, EXCHANGE_V3)


def candidate_query(armed, omitted):
    excludes = ','.join(str(signal) for signal in sorted(omitted))
    exclude_clause = f'AND s.id NOT IN ({excludes})' if excludes else ''
    return f"""SELECT coalesce(jsonb_agg(candidate ORDER BY candidate.occurred_at,candidate.id),'[]'::jsonb)
     FROM (SELECT s.id,s.payload->'log' AS log,
       (extract(epoch FROM s.occurred_at)*1000)::bigint AS "occurredMs",s.expires_at AS expires,s.occurred_at
     FROM demo_delivery.signals s WHERE s.venue='polymarket'
      AND s.occurred_at>={baseline.literal(armed)}::timestamptz AND s.expires_at>clock_timestamp()+interval '8 seconds'
      AND s.payload->>'kind'='polygon-finalized-buy'
      AND s.payload->'log'->>'exchange'='0xe3333700ca9d93003f00f0f71f8515005f6c00aa'
      AND div((s.payload->'log'->>'tokenId')::numeric,452312848583266388373324160190187140051835877600158453279131187530910662656) IN (1,2)
      AND mod((s.payload->'log'->>'tokenId')::numeric,256) IN (0,1)
      AND ( (s.payload->'log'->>'counterparty')=(s.payload->'log'->>'exchange')
            AND (s.payload->'log'->>'feeRaw')::numeric>0
            AND (s.payload->'log'->>'feeRaw')::numeric=10*div((s.payload->'log'->>'makerAmountFilledRaw')::numeric*((s.payload->'log'->>'takerAmountFilledRaw')::numeric-(s.payload->'log'->>'makerAmountFilledRaw')::numeric),NULLIF(200*(s.payload->'log'->>'takerAmountFilledRaw')::numeric,0))
         OR (s.payload->'log'->>'counterparty')<>(s.payload->'log'->>'exchange')
            AND (s.payload->'log'->>'feeRaw')::numeric=0 )
      AND (SELECT count(*) FROM demo_delivery.jobs j WHERE j.signal_id=s.id AND j.finished_at IS NULL
           AND j.lease_token IS NULL AND demo_delivery.pair_live_canonical(j.session_id,s.id)
           AND polygon_prefix_replay.dedicated_stock_pair_live_window_admits(j.session_id,s.id))=2
      {exclude_clause}
     ORDER BY s.occurred_at,s.id LIMIT 4) candidate;"""


def confirmed_selection():
    from market_policy import FeeEvidenceError
    from resolver import Skip

    refused = set()

    def select(armed):
        candidates = json.loads(baseline.psql(candidate_query(armed, refused), timeout=8))
        for item in candidates:
            signal = int(item['id'])
            if item['log']['feeRaw'] != '0':
                return item
            try:
                with ThreadPoolExecutor(2) as pool:
                    first, second = pool.map(lambda endpoint: receipt(endpoint, item['log']['transactionHash']),
                                             ORIGINS)
                if first != second:
                    continue
                verify_maker_metadata(item['log'], first)
            except (Skip, FeeEvidenceError) as error:
                refused.add(signal)
                print(json.dumps(dict(stage='closed-v3-maker-refused', signalId=signal,
                                      reason=error.reason)), flush=True)
                continue
            except (OSError, ValueError, TypeError, KeyError) as error:
                print(json.dumps(dict(stage='closed-v3-maker-witness-unavailable', signalId=signal,
                                      reason=type(error).__name__)), flush=True)
                continue
            age_s = time.time() - item['occurredMs'] / 1000
            if 0 <= age_s < 30 - MIN_PIN_BUDGET:
                print(json.dumps(dict(stage='closed-v3-maker-witnessed', signalId=signal,
                                      remainingMs=int((30 - age_s) * 1000))), flush=True)
                return item
        return None

    return select


def main():
    if ROOT != TARGET or os.getuid() != 0:
        raise SystemExit('Expected the dedicated Oracle release trial root')
    overlay = ROOT / 'overlay'
    for filename, digest in (
        ('direct_polygon_buy.py', '5d5b4f975e5a041d7ce9cbe409b2e533de75ddfeab6ae0c31c16876188a857a1'),
        ('market_policy.py', 'c81c539ae47de4288a8be85d86b999aa498287f80b133e2216401b86e08586a4'),
        ('exchange_v3.py', 'a8ef9529f31a9e0cef825a01d0f8a03b018b92ff4d2ac5e41e57f94e9625964c'),
    ):
        if sha256((overlay / filename).read_bytes()).hexdigest() != digest:
            raise SystemExit('The closed runtime does not match the reviewed fee gate')
    sys.path.insert(0, str(overlay))
    baseline.selected_after = confirmed_selection()
    os.environ['CCT_CLOSED_PAIR_V3_MAKER_EVIDENCE'] = '1'
    runpy.run_path(str(ROOT / 'run-closed-fresh-morning-1209.py'), run_name='__main__')


if __name__ == '__main__':
    main()
