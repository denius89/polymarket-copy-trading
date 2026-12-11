"""Use one scoped writer turn for the sealed pair after the shared book."""
from hashlib import sha256
from pathlib import Path
import sys


def main():
    source, target = map(Path, sys.argv[1:])
    original = source.read_bytes()
    if sha256(original).hexdigest() != 'dcf576fc8e4339287a8cd7a0346f3357cfaf5bdcc31c34c3237812bbfd2f8b09':
        raise ValueError('Unexpected closed quote adapter')
    text = original.decode()
    old = 'from dataclasses import dataclass\n'
    replacement = """from dataclasses import dataclass
import stat
from dedicated_runtime_scope import root as dedicated_pair_root
from closed_polygon_write_turn import _acquire
"""
    if text.count(old) != 1:
        raise ValueError('Unexpected quote imports')
    text = text.replace(old, replacement)
    old = '\n\ndef expire_before_archive(base, scope):'
    replacement = """

@contextmanager
def pair_post_book_turn(until_ns):
    path = dedicated_pair_root() / 'locks' / 'postbook.turn'
    fd = os.open(path, os.O_RDWR | os.O_CLOEXEC | os.O_NOFOLLOW)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ScopeRefusal('Unexpected closed post-book turn')
        _acquire(fd, until_ns / 1_000_000_000)
        yield
    finally:
        os.close(fd)


def set_post_book_budget(db, quote, deadline_ns):
    book = quote['estimate']['book']
    remaining_ms = min((deadline_ns - monotonic_ns()) // 1_000_000,
                       int(book['sourceTimestamp']) + 2000 - utc_ms(),
                       int(quote['expiresAtMs']) - utc_ms())
    if remaining_ms <= 0:
        raise Skip('PERSONAL_QUOTE_EXPIRED')
    db.execute("SELECT set_config('statement_timeout',%s,true), set_config('jit','off',true)",
               (f'{remaining_ms}ms',))


def expire_before_archive(base, scope):"""
    if text.count(old) != 1:
        raise ValueError('Unexpected quote helper position')
    text = text.replace(old, replacement)
    old = """        turn = shared_write_turn(wait_seconds=budget)
        if paired_history_enabled(sid) and os.environ.get('CCT_CLOSED_PAIR_FINANCE_TURN') and not self.paired_turn_held:
            turn = isolated_finance_turn(sid, budget)
        with self.write_lock, turn:
"""
    replacement = """        turn = shared_write_turn(wait_seconds=budget)
        if canonical_finance_enabled(sid):
            turn = pair_post_book_turn(monotonic_ns() + int(budget * 1_000_000_000))
        elif paired_history_enabled(sid) and os.environ.get('CCT_CLOSED_PAIR_FINANCE_TURN') and not self.paired_turn_held:
            turn = isolated_finance_turn(sid, budget)
        turn_started = monotonic_ns()
        with self.write_lock, turn:
            if canonical_finance_enabled(sid):
                print(json.dumps({'stage':'polygon-post-book-write-turn','signalId':job['signalId'],
                                  'waitMs':(monotonic_ns()-turn_started)//1_000_000,
                                  'remainingBookMs':max(0,(deadline_ns-monotonic_ns())//1_000_000)}),flush=True)
"""
    if text.count(old) != 1:
        raise ValueError('Expected exactly one financial turn')
    text = text.replace(old, replacement)
    old = """                if attempt:
                    print(json.dumps({'stage':'polygon-issuer-commit-retry','signalId':job['signalId'],
"""
    replacement = """                set_post_book_budget(db, quote, deadline_ns)
                if attempt:
                    print(json.dumps({'stage':'polygon-issuer-commit-retry','signalId':job['signalId'],
"""
    if text.count(old) != 1:
        raise ValueError('Expected exactly one issuer deadline')
    text = text.replace(old, replacement)
    old = """                            if canonical_finance_enabled(sid):
                                answer = call(db, 'SELECT demo_delivery.pair_live_certified_apply"""
    replacement = """                            if canonical_finance_enabled(sid):
                                set_post_book_budget(db, quote, deadline_ns)
                                answer = call(db, 'SELECT demo_delivery.pair_live_certified_apply"""
    if text.count(old) != 1:
        raise ValueError('Expected exactly one writer deadline')
    text = text.replace(old, replacement)
    compile(text, str(target), 'exec')
    with target.open('x') as out:
        out.write(text)


if __name__ == '__main__':
    main()
