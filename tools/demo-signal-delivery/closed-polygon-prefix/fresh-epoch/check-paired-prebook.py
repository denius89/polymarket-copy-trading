"""Exercise the exact compiled overlay over the retained Unix socket protocol."""

import argparse
from concurrent.futures import Future, ThreadPoolExecutor
from contextlib import closing, contextmanager
from dataclasses import replace
from fractions import Fraction
import json
from pathlib import Path
import runpy
import shutil
import sys
from tempfile import TemporaryDirectory
from threading import Event, RLock, Thread
import time
from types import SimpleNamespace


FOLDER = Path(__file__).resolve().parent
DELIVERY = FOLDER.parents[1]
CAPACITY = DELIVERY / 'closed-polygon-capacity'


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
    from closed_shared_polygon_book import BOOK_WAIT_NS, Book, BookingSocket, GateSkip, Handler, Market, PairBookUpdates, market_wire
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
    lock = RLock()
    book_state = SimpleNamespace(lock=lock, changed=PairBookUpdates(lock), books={}, invalidated=set(),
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
        book = Book(key, 'fixture', 1, 'fixture-revision', utc(), clock(), utc(),
                    ((Fraction(49, 100), Fraction(2)),), ((Fraction(1, 2), Fraction(5)),),
                    'fixed-levels', 'fixture-one-shot', True)
        with book_state.changed:
            book_state.books[key] = book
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

            alone = signal('b')
            with expect('BOOK_WAIT_TIMEOUT'):
                snapshot(first, alone, 2, lease_seconds=2.15)
            with expect('BOOK_WAIT_TIMEOUT'):
                snapshot(clients[participants[1]], alone, 2)
            assert len(acquired) == 1
        finally:
            server.shutdown()
            loop.join()

    with closing(broker.journal.connect()) as db:
        claims = db.execute('SELECT execution FROM acquisitions').fetchall()
    assert claims == [(paired.event['executionId'],)]
    return {'sameBook': True, 'acquisitions': len(acquired), 'bothFinalFences': True, 'staleBookRefused': True,
            'noReadWithOneClaim': True, 'latePeerCannotRevive': True, 'earlyPreviewDoesNotRead': True}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--retained', type=Path, required=True, help='retained 47555 quote and direct sources')
    args = parser.parse_args()
    with TemporaryDirectory(prefix='paired-prebook-') as name:
        folder = Path(name)
        stock = folder / 'stock'
        stock.mkdir()
        runpy.run_path(str(CAPACITY / 'check-book.py'))['assemble'](stock)
        for file in ('closed_polygon_quote.py', 'direct_polygon_buy.py'):
            shutil.copyfile(args.retained / file, stock / file)
        file = 'closed_polygon_capacity_book.py'
        shutil.copyfile(CAPACITY / file, stock / file)
        compiled = folder / 'compiled'
        fingerprints = runpy.run_path(str(FOLDER / 'build-paired-prebook.py'))['build'](stock, compiled)
        sys.path.insert(0, str(compiled))
        print(json.dumps({'acceptance':run(folder), 'fingerprints':fingerprints}, sort_keys=True))


if __name__ == '__main__':
    main()
