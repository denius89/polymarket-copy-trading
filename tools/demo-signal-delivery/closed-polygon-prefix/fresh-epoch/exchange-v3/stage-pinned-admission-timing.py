"""Stage timings for the exact closed quote adapter used by the sealed pair."""
from hashlib import sha256
from pathlib import Path
import sys


def main():
    source, target = map(Path, sys.argv[1:])
    original = source.read_bytes()
    if sha256(original).hexdigest() != 'c3549cdb78fee6a010081d3c430d233674f4245a2ec5c399cb60519e9e98c7dd':
        raise ValueError('Unexpected closed quote adapter')
    text = original.decode()
    old = """        with self.base.connection(self.base.writer) as db:
            reply, cursor = read_call(db, 'SELECT demo_delivery.pair_live_certified_lookup_scope(%s::uuid,%s::text,%s::bigint)',
                                      scope.session_id, event['executionId'], int(self.resolved.evidence['signalId']))
"""
    new = """        signal_id = int(self.resolved.evidence['signalId'])
        started = monotonic_ns()
        outcome = 'error'
        try:
            remaining = event['signalAtMs'] + 28_000 - utc_ms()
            if remaining <= 0:
                raise Skip('PERSONAL_QUOTE_EXPIRED')
            with self.base.connection(self.base.writer) as db:
                db.execute("SELECT set_config('statement_timeout',%s,true)", (f'{min(2500, remaining)}ms',))
                reply, cursor = read_call(db, 'SELECT demo_delivery.pair_live_certified_lookup_scope(%s::uuid,%s::text,%s::bigint)',
                                          scope.session_id, event['executionId'], signal_id)
            outcome = 'checked'
        finally:
            print(json.dumps({'stage':'polygon-prebook-account-check','signalId':signal_id,
                              'elapsedMs':(monotonic_ns()-started)//1_000_000,
                              'sourceAgeMs':utc_ms()-event['signalAtMs'],'outcome':outcome}),flush=True)
"""
    if text.count(old) != 1:
        raise ValueError('Expected exactly one certified account lookup')
    text = text.replace(old, new)

    old = """                    if os.environ.get('CCT_CLOSED_PAIR_PREARCHIVE_EXPIRY') == '1':
                        # Leave the original book window available. A cold archive
                        # proof must not force a second attempt at the same claim.
                        claim_budget_ms = min(6000, until_ms - utc_ms() - 2000)
                        if claim_budget_ms <= 0:
                            raise Skip('PERSONAL_QUOTE_EXPIRED')
                        db.execute("SELECT set_config('statement_timeout',%s,true)", (f'{claim_budget_ms}ms',))
"""
    new = """                    # The paired book broker needs at least two seconds before source expiry.
                    claim_budget_ms = min(2500, until_ms - utc_ms() - 2000)
                    if claim_budget_ms <= 0:
                        raise Skip('PERSONAL_QUOTE_EXPIRED')
                    db.execute("SELECT set_config('statement_timeout',%s,true)", (f'{claim_budget_ms}ms',))
"""
    if text.count(old) != 1:
        raise ValueError('Expected exactly one certified claim budget')
    text = text.replace(old, new)
    old = """                if not job:
                    raise Skip('POLYGON_QUEUE_NOT_READY')
                if job.get('state') == 'predecessor':
"""
    new = """                claim_result = job.get('state', 'granted') if job else 'not_ready'
                print(json.dumps({'stage':'polygon-prebook-claim-result','signalId':signal_id,
                                  'elapsedMs':round((monotonic()-claim_started)*1000),
                                  'sourceAgeMs':utc_ms()-event['signalAtMs'],'outcome':claim_result}),flush=True)
                if not job:
                    raise Skip('POLYGON_QUEUE_NOT_READY')
                if job.get('state') == 'predecessor':
"""
    if text.count(old) != 1:
        raise ValueError('Expected exactly one certified claim result')
    text = text.replace(old, new)
    compile(text, str(target), 'exec')
    with target.open('x') as out:
        out.write(text)


if __name__ == '__main__':
    main()
