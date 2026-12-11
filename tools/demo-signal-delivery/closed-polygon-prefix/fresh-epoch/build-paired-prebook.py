"""Build the two-session prebook changes against the exact 47555 overlay."""

import argparse
import ast
from hashlib import sha256
import json
from pathlib import Path


PINNED = {
    'closed_polygon_capacity_book.py': '5fcba337adb7aaa6b4ec37cd3bb853a96ef8847cd1f44a1a69df56b4d93bd730',
    'closed_polygon_pair_book.py': '52e251a3643c11f7dc40d542d8dcc5cdd746a3552282f9261681eaf91f07570f',
    'closed_shared_polygon_book.py': '9da5f49f48309a1d481e5b32c456dbf674c39da4564c479ef3afd5969da1b53d',
    'closed_polygon_quote.py': '215f5f200d6b7b5234a6904622cbba4670acfb7376d7b4214a8580ea6ce74c1a',
    'direct_polygon_buy.py': 'c32c5163e03dd357456ad56d8456db96e5c273d12b3b5905cc277f7e3280e9df',
}


def once(text, before, after):
    if text.count(before) != 1:
        raise ValueError(f'Unexpected anchored baseline near {before!r}')
    return text.replace(before, after)


def build(baseline, output):
    assets = {}
    for name, expected in PINNED.items():
        source = (baseline / name).read_bytes()
        if sha256(source).hexdigest() != expected:
            raise ValueError(f'Unexpected baseline hash for {name}')
        assets[name] = source.decode()

    capacity = assets['closed_polygon_capacity_book.py']
    capacity = once(capacity, '\ndef main():\n', '''
from paired_prebook import PairPrebookBroker, PairPrebookGate


class CapacityBookGate(PairPrebookGate, CapacityBookGate):
    pass


class CapacityBookBroker(PairPrebookBroker, CapacityBookBroker):
    pass


def main():
''')
    shared = once(assets['closed_shared_polygon_book.py'],
                  'deadline = min(window.deadline_ns, self.clock() + BOOK_WAIT_NS)',
                  'deadline = min(window.deadline_ns, self.clock() + getattr(self, "request_wait_ns", BOOK_WAIT_NS))')
    shared = once(shared, '\nclass MarketFeed:', '''
class PairContinuityGate(HybridBookGate):
    def __init__(self):
        super().__init__()
        self.continuity = 0

    def configure(self, market, policy, baseline):
        with self.changed:
            previous = self.generation
            generation = super().configure(market, policy, baseline)
            if generation != previous:
                self.continuity += 1
            return generation

    def ws_invalidated(self, generation, *, stamp=None, terminal=False, disconnected=False):
        with self.changed:
            if generation == self.generation and (disconnected or terminal):
                self.continuity += 1
            return super().ws_invalidated(generation, stamp=stamp, terminal=terminal, disconnected=disconnected)


class MarketFeed:''')
    shared = once(shared, 'self.gate = HybridBookGate()', 'self.gate = PairContinuityGate() if paired else HybridBookGate()')
    shared = once(shared, '            if current != book or invalidated or terminal or newer_delta:',
                  '''            if hasattr(record, 'open_refusals'):
                with self.changed:
                    continuity = (gate.generation, gate.continuity)
                    if continuity != record.initial_continuity:
                        raise GateSkip('BOOK_WAIT_TIMEOUT')
                    same_record = self.signals.get(execution) is record and record.pinned is book
                    if (opening and not terminal and same_record and not record.refreshed and not record.lease_granted
                            and record.served == self.participants
                            and (newer_delta or record.refused_book == evidence_ref)):
                        record.refused_book = evidence_ref
                        record.refresh_continuity = continuity
                        record.refresh_stamp = max(record.refresh_stamp, gate.delta_stamp)
                        record.open_refusals.add(participant)
                        raise GateSkip('BOOK_CHANGED')
            if current != book or invalidated or terminal or newer_delta:''')
    shared = once(shared,
                  '                        record.lease_granted = True\n                        record.refresh_allowed = False',
                  '''                        if phase == 'open' and hasattr(record, 'opened_participants'):
                            if participant in record.opened_participants:
                                raise GateSkip('BOOK_WAIT_TIMEOUT')
                            record.opened_participants.add(participant)
                        record.lease_granted = True
                        record.refresh_allowed = False''')
    quote = once(assets['closed_polygon_quote.py'],
                 "            self.prepared = (log, job['version'], binding, job)\n",
                 """            self.prepared = (log, job['version'], binding, job)
            from paired_prebook import mark_claim_ready
            native_expiry_ms = int(timestamp(job['expiresAt']).timestamp() * 1000)
            # The stock lease expires at min(source expiry, DB claim time + 15s).
            # Starting its local upper bound before the call leaves a margin.
            lease_deadline_ns = int(claim_started * 1_000_000_000) + 15_000_000_000
            mark_claim_ready(event, signal_id, native_expiry_ms, lease_deadline_ns)
""")
    changed = {
        'closed_polygon_capacity_book.py': capacity,
        'closed_shared_polygon_book.py': shared,
        'closed_polygon_quote.py': quote,
        'paired_prebook.py': Path(__file__).with_name('paired_prebook.py').read_text(),
    }
    for name, source in changed.items():
        ast.parse(source, filename=name)
    output.mkdir(mode=0o700)
    for name, source in changed.items():
        with (output / name).open('x') as file:
            file.write(source)
    return {name: sha256(source.encode()).hexdigest() for name, source in changed.items()}


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument('--baseline', type=Path, required=True)
    args.add_argument('--output', type=Path, required=True)
    options = args.parse_args()
    print(json.dumps({'baseline': PINNED, 'built': build(options.baseline, options.output)}, indent=2, sort_keys=True))


if __name__ == '__main__':
    main()
