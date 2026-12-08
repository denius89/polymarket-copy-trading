"""Restore independent, account-scoped writers for the closed ExchangeV3 pair."""
from hashlib import sha256
from pathlib import Path
import sys


def main():
    source, target = map(Path, sys.argv[1:])
    original = source.read_bytes()
    expected = '28610c7e96068da823fd581bc569d2813b87b83a679c143684e235b74f3d2f41'
    if sha256(original).hexdigest() != expected:
        raise ValueError('Unexpected serialized ExchangeV3 quote adapter')
    text = original.decode()
    text = text.replace(
        'import stat\nfrom dedicated_runtime_scope import root as dedicated_pair_root\n'
        'from closed_polygon_write_turn import _acquire\n', '', 1)
    start = text.index('@contextmanager\ndef pair_post_book_turn')
    end = text.index('def set_post_book_budget', start)
    text = text[:start] + text[end:]

    old = '            turn = pair_post_book_turn(monotonic_ns() + int(budget * 1_000_000_000))'
    if text.count(old) != 1:
        raise ValueError('Expected exactly one pair-wide turn')
    # The canonical branch requires the existing pre-book account lock above
    # this block and holds it through commit. Both account transactions retain
    # SERIALIZABLE isolation, their deadline and the final shared-book fence.
    text = text.replace(old, '            turn = nullcontext()', 1)
    text = text.replace("'polygon-post-book-write-turn'", "'polygon-post-book-account-lock'", 1)
    compile(text, str(target), 'exec')
    with target.open('x') as out:
        out.write(text)


if __name__ == '__main__':
    main()
