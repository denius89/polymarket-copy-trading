"""Post-claim rendezvous for the dedicated two-owner capacity overlay."""

from concurrent.futures import Future, TimeoutError as FutureTimeout
from contextlib import contextmanager
from dataclasses import replace
from threading import Thread, local
import json
import re
import time

from closed_shared_polygon_book import BOOK_WAIT_NS, GateSkip, MAX_SIGNALS, NS, PendingBook


_ROSTER = frozenset({'target', 'personal'})
_CLAIM = local()
_SIGNAL_NS = 30 * NS
_COMMIT_RESERVE_NS = 2 * NS


def mark_claim_ready(event, signal_id, source_expiry_ms, lease_deadline_ns):
    """Called in the financial thread after the certified claim has committed."""
    if source_expiry_ms != event['signalAtMs'] + 30_000 or lease_deadline_ns <= time.monotonic_ns():
        raise GateSkip('BOOK_WAIT_TIMEOUT')
    _CLAIM.ready = (event['executionId'], signal_id, source_expiry_ms, lease_deadline_ns)
    _CLAIM.book_ref = None


class PairPrebookGate:
    request_wait_ns = _SIGNAL_NS

    def begin(self, signal, delay_ms, delay_evidence):
        window = super().begin(signal, delay_ms, delay_evidence)
        ready = getattr(_CLAIM, 'ready', None)
        if ready is None or ready[0] != signal.event['executionId']:
            raise GateSkip('BOOK_BROKER_PROTOCOL')
        source_deadline = signal.first_ns + _SIGNAL_NS - signal.age_ms * 1_000_000
        return replace(window, deadline_ns=min(source_deadline, ready[3]) - _COMMIT_RESERVE_NS)

    @contextmanager
    def exchange(self, operation, fields, timeout):
        if operation == 'book':
            ready = getattr(_CLAIM, 'ready', None)
            if ready is None or ready[0] != fields['execution']:
                raise GateSkip('BOOK_BROKER_PROTOCOL')
            fields = dict(fields, signalId=ready[1], signalExpiresAtMs=ready[2])
            if fields.get('refreshBeforeLease'):
                fields['refusedBook'] = _CLAIM.book_ref
        with super().exchange(operation, fields, timeout) as reply:
            yield reply

    def wait_candidate(self, window, *, recompute=False):
        book = super().wait_candidate(window, recompute=recompute)
        _CLAIM.book_ref = book.evidence_ref
        return book

    def finish(self):
        _CLAIM.ready = None
        return super().finish()


class PairPrebookBroker:
    def __init__(self, participants, deadline, journal):
        if frozenset(participants) != _ROSTER:
            raise ValueError('Expected the dedicated two-owner roster')
        super().__init__(participants, deadline, journal)

    def request_preview(self, participant, market, request):
        # Retain the stock preview wire and its diagnostic response. Preparing
        # feeds and parameters is fine; it cannot start an execution snapshot.
        received = time.time_ns() // 1_000_000
        if (type(request.get('sourceAtMs')) is not int
                or not 0 <= received - request['sourceAtMs'] < 30_000):
            raise GateSkip('BOOK_WAIT_TIMEOUT')
        if (participant not in _ROSTER or market.venue != 'polymarket' or market.side != 'BUY'
                or not self._proof_id(request.get('execution'))
                or not self._proof_id(request.get('fingerprint'))):
            raise GateSkip('BOOK_BROKER_PROTOCOL')

    @staticmethod
    def _proof_id(value):
        return isinstance(value, str) and re.fullmatch('[a-f0-9]{64}', value) is not None

    def _rendezvous(self, participant, market, execution, identity, signal_id, start, deadline, expiry_ns):
        with self.changed:
            now = time.monotonic_ns()
            feed = self.markets.get((market.market, market.token))
            if feed is None or feed.market != market or not feed.preparation.done():
                raise GateSkip('BOOK_MARKET_CHANGED')
            feed.preparation.result()
            record = self.signals.get(execution)
            if record is None:
                self.signals = {key: item for key, item in self.signals.items() if item.expires > now / NS}
                if len(self.signals) >= MAX_SIGNALS:
                    raise GateSkip('BOOK_WAIT_TIMEOUT')
                record = PendingBook(identity, feed, expiry_ns / NS)
                record.signal_id = signal_id
                record.result = Future()
                record.ready = {}
                record.common_deadline = None
                record.refused_book = None
                record.refresh_stamp = 0
                record.initial_continuity = None
                record.refresh_continuity = None
                record.open_refusals = set()
                record.opened_participants = set()
                record.refresh_requests = {}
                record.replacement = Future()
                self.signals[execution] = record
            elif record.identity != identity or record.feed is not feed or record.signal_id != signal_id:
                raise GateSkip('BOOK_IDENTITY_CONFLICT')
            previous = record.ready.setdefault(participant, (start, deadline, now))
            if (previous[0], previous[1]) != (start, deadline):
                raise GateSkip('BOOK_IDENTITY_CONFLICT')

            if record.ready.keys() == _ROSTER and record.common_deadline is None:
                lower = max(max(proof_start, arrival) for proof_start, _, arrival in record.ready.values())
                record.common_deadline = min(lower + BOOK_WAIT_NS, expiry_ns,
                                             *(cutoff for _, cutoff, _ in record.ready.values()))
                if lower >= record.common_deadline:
                    record.result.set_exception(GateSkip('BOOK_WAIT_TIMEOUT'))
                else:
                    try:
                        Thread(target=self._read, args=(record, execution, lower, record.common_deadline),
                               name='polygon-pair-post-claim-book', daemon=True).start()
                    except RuntimeError as error:
                        record.result.set_exception(GateSkip('BOOK_WAIT_TIMEOUT'))
                        raise GateSkip('BOOK_WAIT_TIMEOUT') from error
                    print(json.dumps({'stage':'polygon-pair-book-rendezvous','signalId':signal_id,
                                      'executionId':execution,'maxReadyNs':str(lower),
                                      'deadlineNs':str(record.common_deadline)}), flush=True)
            return record

    def _read_replacement(self, record, lower, deadline):
        try:
            gate = record.feed.gate
            with gate.lock:
                if gate.terminal or (gate.generation, gate.continuity) != record.refresh_continuity:
                    raise GateSkip('BOOK_WAIT_TIMEOUT')
            book = self.acquire(record.feed, record.identity[2], deadline)
            if (not book.eligible or not lower < book.received_ns <= deadline
                    or book.evidence_ref == record.refused_book):
                raise GateSkip('BOOK_WAIT_TIMEOUT')
            with self.changed:
                record.pinned = book
                record.served.clear()
            record.replacement.set_result(book)
        except Exception as error:
            record.replacement.set_exception(error if isinstance(error, GateSkip) else GateSkip('BOOK_WAIT_TIMEOUT'))

    def _request_replacement(self, execution, identity, signal_id, participant, start, deadline, refused):
        with self.changed:
            record = self.signals.get(execution)
            if (record is None or record.identity != identity or record.signal_id != signal_id
                    or record.lease_granted or refused is None or refused != record.refused_book
                    or participant not in record.open_refusals or participant in record.refresh_requests
                    or record.ready[participant][0] != start):
                raise GateSkip('BOOK_WAIT_TIMEOUT')
            deadline = min(deadline, record.common_deadline)
            if time.monotonic_ns() >= deadline:
                raise GateSkip('BOOK_WAIT_TIMEOUT')
            record.refresh_requests[participant] = deadline
            if record.refresh_requests.keys() == _ROSTER:
                record.refreshed = True
                deadline = min(record.refresh_requests.values())
                refresh_start = time.monotonic_ns()
                if refresh_start >= deadline:
                    record.replacement.set_exception(GateSkip('BOOK_WAIT_TIMEOUT'))
                else:
                    try:
                        Thread(target=self._read_replacement, args=(record, refresh_start, deadline),
                               name='polygon-pair-replacement-book', daemon=True).start()
                    except RuntimeError as error:
                        record.replacement.set_exception(GateSkip('BOOK_WAIT_TIMEOUT'))
                        raise GateSkip('BOOK_WAIT_TIMEOUT') from error
            return record, deadline

    def pin(self, participant, market, request):
        now = time.monotonic_ns()
        age_ms = time.time_ns() // 1_000_000 - request['sourceAtMs']
        execution, fingerprint = request['execution'], request['fingerprint']
        signal_id, expires_ms = request['signalId'], request['signalExpiresAtMs']
        start, deadline = request['startNs'], request['deadlineNs']
        if (participant not in _ROSTER or market.venue != 'polymarket' or market.side != 'BUY'
                or not self._proof_id(execution) or not self._proof_id(fingerprint)
                or type(signal_id) is not int or signal_id < 1
                or type(expires_ms) is not int or expires_ms != request['sourceAtMs'] + 30_000):
            raise GateSkip('BOOK_BROKER_PROTOCOL')
        if (not 0 <= age_ms < 30_000 or type(start) is not int or not now - _SIGNAL_NS < start <= now
                or type(deadline) is not int or not now < deadline <= now + _SIGNAL_NS):
            raise GateSkip('BOOK_WAIT_TIMEOUT')
        expiry_ns = now + (30_000 - age_ms) * 1_000_000 - _COMMIT_RESERVE_NS
        deadline = min(deadline, expiry_ns)
        if deadline <= now:
            raise GateSkip('BOOK_WAIT_TIMEOUT')
        identity = fingerprint, market, request['sourceAtMs']
        if request.get('refreshBeforeLease') is True:
            record, cutoff = self._request_replacement(execution, identity, signal_id, participant,
                                                       start, deadline, request.get('refusedBook'))
            result = record.replacement
        else:
            record = self._rendezvous(participant, market, execution, identity, signal_id, start, deadline, expiry_ns)
            result = record.result
            cutoff = deadline
        try:
            book = result.result(timeout=max(0, (cutoff - time.monotonic_ns()) / NS))
        except FutureTimeout as error:
            raise GateSkip('BOOK_WAIT_TIMEOUT') from error

        cutoff = min(cutoff, record.common_deadline)
        gate = record.feed.gate
        if not gate.lock.acquire(timeout=max(0, (cutoff - time.monotonic_ns()) / NS)):
            raise GateSkip('BOOK_WAIT_TIMEOUT')
        try:
            continuity = (gate.generation, gate.continuity)
            if result is record.replacement and (
                    continuity != record.refresh_continuity
                    or book.source_time < record.refresh_stamp):
                raise GateSkip('BOOK_WAIT_TIMEOUT')
            if (gate.books.get(book.key) != book or book.key in gate.invalidated
                    or gate.terminal or book.source_time < gate.delta_stamp):
                raise GateSkip('BOOK_WAIT_TIMEOUT')
            if result is record.result:
                with self.changed:
                    if record.initial_continuity is None:
                        record.initial_continuity = continuity
                    elif continuity != record.initial_continuity:
                        raise GateSkip('BOOK_WAIT_TIMEOUT')
        finally:
            gate.lock.release()
        with self.changed:
            if time.monotonic_ns() >= cutoff or record.pinned is not book:
                raise GateSkip('BOOK_WAIT_TIMEOUT')
            lower = max(max(proof_start, arrival) for proof_start, _, arrival in record.ready.values())
            return self.book_for(record, participant, lower, cutoff)
