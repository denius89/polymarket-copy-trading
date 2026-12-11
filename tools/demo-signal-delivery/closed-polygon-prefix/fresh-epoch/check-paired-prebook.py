"""Exercise the exact compiled overlay over the retained Unix socket protocol."""

import argparse
from concurrent.futures import Future, ThreadPoolExecutor
from contextlib import closing, contextmanager
from dataclasses import replace
from fractions import Fraction
import json
from pathlib import Path
import runpy
import sys
from tempfile import TemporaryDirectory
from threading import Barrier, Event, RLock, Thread
import time
from types import SimpleNamespace


FOLDER = Path(__file__).resolve().parent


@contextmanager
def expect(reason):
    from closed_shared_polygon_book import GateSkip
    try:
        yield
    except GateSkip as error:
        assert error.reason == reason, (error.reason, reason)
    else:
        raise AssertionError('Expected refusal: ' + reason)


def run(folder):
    from book_engine import Signal
    from closed_polygon_capacity_book import AcquisitionJournal, CapacityBookBroker, CapacityBookGate
    from closed_shared_polygon_book import BOOK_WAIT_NS, Book, BookingSocket, GateSkip, Handler, Market, PairBookUpdates, PairContinuityGate, market_wire
    from paired_prebook import mark_claim_ready

    clock = time.monotonic_ns
    utc = lambda: time.time_ns() // 1_000_000
    ns = 1_000_000_000
    participants = ('target', 'personal')
    path = folder / 'book.sock'
    state = folder / 'book.sqlite'
    AcquisitionJournal.create(state)
    broker = CapacityBookBroker(participants, time.monotonic() + 30, AcquisitionJournal(state))
    market = Market('polymarket', '0x' + '1' * 64, '2', '0x' + '3' * 40, 'closed')
    key = market.venue, market.market, market.token
    continuity_gate = PairContinuityGate()
    continuity_gate.key, continuity_gate.generation = key, 'continuity-fixture'
    continuity_gate.changed = PairBookUpdates(continuity_gate.lock)
    with continuity_gate.lock:
        with_writer_waiting = Thread(
            target=continuity_gate.ws_invalidated, args=(continuity_gate.generation,),
            kwargs={'disconnected': True}, daemon=True)
        with_writer_waiting.start()
        deadline = time.monotonic() + 1
        while not continuity_gate.changed.new_update_waits() and time.monotonic() < deadline:
            time.sleep(.002)
        assert continuity_gate.changed.new_update_waits()
    with_writer_waiting.join(timeout=1)
    assert not with_writer_waiting.is_alive() and continuity_gate.continuity == 1
    lock = RLock()
    book_state = SimpleNamespace(lock=lock, changed=PairBookUpdates(lock), books={}, invalidated=set(),
                                 generation='fixture-connection', continuity=0,
                                 terminal=False, delta_stamp=0, utc=utc, clock=clock)
    prep = Future()
    prep.set_result(({}, 0))
    broker.markets[(market.market, market.token)] = SimpleNamespace(market=market, preparation=prep, gate=book_state)
    acquired = []
    first_wait = Event()
    second_sent = Event()

    def capture(_, source_at, deadline):
        acquired.append((source_at, clock(), deadline))
        assert second_sent.is_set()
        while utc() < book_state.delta_stamp:
            time.sleep(.001)
        sequence = len(acquired)
        book = Book(key, 'fixture', sequence, f'fixture-revision-{sequence}', utc(), clock(), utc(),
                    ((Fraction(49, 100), Fraction(2)),), ((Fraction(1, 2), Fraction(5)),),
                    'fixed-levels', f'fixture-{sequence}', True)
        with book_state.changed:
            book_state.books[key] = book
            book_state.invalidated.discard(key)
        return book

    broker.acquire = capture
    initial_pin = broker.pin

    def observe_first_request(participant, requested_market, request):
        if participant == participants[0]:
            first_wait.set()
        return initial_pin(participant, requested_market, request)

    broker.pin = observe_first_request
    clients = {participant: CapacityBookGate(path, participant, wait=lambda _: False) for participant in participants}
    for client in clients.values():
        client.configure(market, {'priceTick':'0.01', 'minimumQuantity':'1'},
                         {'market':market.market, 'asset_id':market.token, 'tick_size':'0.01', 'min_order_size':'1'})

    def signal(character):
        verified_ns = clock() - ns
        event = {'executionId': character * 64, 'fingerprint': 'f' * 64, 'signalAtMs': utc() - 1500,
                 'venueReceipt': {'finality': {'checkedMonotonicNs': str(verified_ns), 'checkedAtMs': utc() - 1000}}}
        return Signal(event, key, verified_ns, 500, verified_ns)

    def snapshot(client, candidate, signal_id, lease_seconds=12):
        mark_claim_ready(candidate.event, signal_id, candidate.event['signalAtMs'] + 30_000,
                         clock() + int(lease_seconds * ns))
        try:
            window = client.begin(candidate, 250, 'fixture-market-delay')
            book = client.wait_candidate(window)
            return window, book
        finally:
            client.finish()

    paired = signal('a')
    with BookingSocket(str(path), Handler) as server:
        path.chmod(0o600)
        server.broker = broker
        loop = Thread(target=server.serve_forever, kwargs={'poll_interval': .005}, daemon=True)
        loop.start()
        try:
            first = clients[participants[0]]
            with expect('BOOK_BROKER_PROTOCOL'):
                first.begin(paired, 250, 'fixture-market-delay')
            # Market preparation and early read-ahead are not executable quotes.
            with first.exchange('early-pair-book', {'market':market_wire(market), 'execution':paired.event['executionId'],
                'fingerprint':paired.event['fingerprint'], 'sourceAtMs':paired.event['signalAtMs'], 'eligibleNs':clock()}, .5):
                pass
            assert not acquired
            with ThreadPoolExecutor(2) as pool:
                waiting = pool.submit(snapshot, first, paired, 1)
                assert first_wait.wait(1)
                time.sleep(BOOK_WAIT_NS / ns + .10)
                assert not acquired and not waiting.done()
                # This participant's finality and start also differ from the first.
                later_ns = clock() - ns // 3
                later_event = dict(paired.event, venueReceipt={'finality':{'checkedMonotonicNs': str(later_ns),
                                                                           'checkedAtMs': utc() - 330}})
                later = replace(paired, event=later_event, validated_ns=later_ns)
                second_sent.set()
                other = pool.submit(snapshot, clients[participants[1]], later, 1)
                wa, ba = waiting.result(timeout=2)
                wb, bb = other.result(timeout=2)
            assert wa.start_ns < wb.start_ns and ba == bb and len(acquired) == 1
            rec = broker.signals[paired.event['executionId']]
            lower = max(arrival for _, _, arrival in rec.ready.values())
            assert lower < ba.received_ns and acquired[0][1] >= lower
            assert acquired[0][2] <= lower + BOOK_WAIT_NS and ba.received_ns <= acquired[0][2]
            for name, window in zip(participants, (wa, wb)):
                guard = clients[name].guard(window, ba)
                proof = {'book':{'revision': ba.revision, 'evidenceRef':ba.evidence_ref}}
                with guard.commit_lock:
                    assert guard(window.signal.event, proof)
                    assert guard(window.signal.event, proof)
            book_state.utc = lambda: ba.source_time + 2001
            with expect('BOOK_AGE'):
                with first.guard(wa, ba).commit_lock:
                    pass
            book_state.utc = utc
            with book_state.changed:
                book_state.delta_stamp = ba.source_time + 1
            with expect('BOOK_WAIT_TIMEOUT'):
                with first.guard(wa, ba).commit_lock:
                    pass
            with book_state.changed:
                book_state.delta_stamp = 0

            alone = signal('b')
            with expect('BOOK_WAIT_TIMEOUT'):
                snapshot(first, alone, 2, lease_seconds=2.15)
            with expect('BOOK_WAIT_TIMEOUT'):
                snapshot(clients[participants[1]], alone, 2)
            assert len(acquired) == 1

            changed = signal('c')
            def invalidate():
                with book_state.changed:
                    previous = book_state.books[key]
                    book_state.delta_stamp = previous.source_time + 1
                    book_state.invalidated.add(key)

            both_have_book = Barrier(2, action=invalidate, timeout=2)
            both_have_replacement = Barrier(2, timeout=2)

            def replace_before_open(client):
                mark_claim_ready(changed.event, 3, changed.event['signalAtMs'] + 30_000, clock() + 10 * ns)
                try:
                    window = client.begin(changed, 250, 'fixture-market-delay')
                    first_book = client.wait_candidate(window)
                    both_have_book.wait()
                    with expect('BOOK_CHANGED'):
                        with client.guard(window, first_book).commit_lock:
                            pass
                    replacement = client.wait_candidate(window, recompute=True)
                    both_have_replacement.wait()
                    proof = {'book':{'revision': replacement.revision, 'evidenceRef':replacement.evidence_ref}}
                    guard = client.guard(window, replacement)
                    with guard.commit_lock:
                        assert guard(window.signal.event, proof)
                        assert guard(window.signal.event, proof)
                    with expect('BOOK_WAIT_TIMEOUT'):
                        with client.guard(window, replacement).commit_lock:
                            pass
                    return first_book, replacement
                finally:
                    client.finish()

            with ThreadPoolExecutor(2) as pool:
                trials = [pool.submit(replace_before_open, clients[name]) for name in participants]
                a, b = [trial.result(timeout=5) for trial in trials]
            assert a == b and a[0].evidence_ref != a[1].evidence_ref
            assert len(acquired) == 3 and acquired[-1][2] <= acquired[-2][2]
            disconnected = signal('d')
            old_book_seen = Barrier(2, action=invalidate, timeout=2)
            def disconnect():
                with book_state.changed:
                    book_state.continuity += 1
                    book_state.delta_stamp = 0

            both_refused = Barrier(2, action=disconnect, timeout=2)

            def reject_after_disconnect(client):
                mark_claim_ready(disconnected.event, 4, disconnected.event['signalAtMs'] + 30_000, clock() + 10 * ns)
                try:
                    window = client.begin(disconnected, 250, 'fixture-market-delay')
                    old = client.wait_candidate(window)
                    old_book_seen.wait()
                    with expect('BOOK_CHANGED'):
                        with client.guard(window, old).commit_lock:
                            pass
                    both_refused.wait()
                    with expect('BOOK_WAIT_TIMEOUT'):
                        client.wait_candidate(window, recompute=True)
                finally:
                    client.finish()

            with ThreadPoolExecutor(2) as pool:
                trials = [pool.submit(reject_after_disconnect, clients[name]) for name in participants]
                for trial in trials:
                    trial.result(timeout=5)
            assert len(acquired) == 4
        finally:
            server.shutdown()
            loop.join()

    with closing(broker.journal.connect()) as db:
        claims = db.execute('SELECT execution FROM acquisitions').fetchall()
    assert set(claims) == {(item.event['executionId'],) for item in (paired, changed, disconnected)}
    return {'sameBook': True, 'acquisitions': len(acquired), 'bothFinalFences': True, 'staleBookRefused': True,
            'noReadWithOneClaim': True, 'latePeerCannotRevive': True, 'earlyPreviewDoesNotRead': True,
            'oneSharedReplacementBeforeOpen': True, 'replacementAfterOpenRefused': True,
            'replacementAfterDisconnectRefused': True}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--retained', type=Path, required=True, help='complete retained 47555 runtime')
    args = parser.parse_args()
    with TemporaryDirectory(prefix='paired-prebook-') as name:
        folder = Path(name)
        compiled = folder / 'compiled'
        retained = args.retained.resolve(strict=True)
        fingerprints = runpy.run_path(str(FOLDER / 'build-paired-prebook.py'))['build'](retained, compiled)
        sys.path[:0] = [str(compiled), str(retained)]
        print(json.dumps({'acceptance':run(folder), 'fingerprints':fingerprints}, sort_keys=True))


if __name__ == '__main__':
    main()
