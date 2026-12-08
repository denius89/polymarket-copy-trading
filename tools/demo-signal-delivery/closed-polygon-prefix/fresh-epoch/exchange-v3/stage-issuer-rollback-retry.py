"""Retry once when PostgreSQL confirms the issuer statement rolled back."""
from hashlib import sha256
from pathlib import Path
import sys


def main():
    source, target = map(Path, sys.argv[1:])
    original = source.read_bytes()
    if sha256(original).hexdigest() != '82188fa7767909882c6ee055ea4ef8e8247deb77c258f55b71a0730b4af6ba58':
        raise ValueError('Unexpected timed closed quote adapter')
    text = original.decode()
    old = """                issued = call(db, "SELECT polygon_prefix_replay.receipt_certified_issue(%s::jsonb,%s::uuid,'paired')",
                              Jsonb(quote), job['lease'])
                if issued != expected:
                    raise ScopeRefusal('Personal quote issuer returned a different identity')
                try:
                    db.commit()
"""
    new = """                try:
                    issued = call(db, "SELECT polygon_prefix_replay.receipt_certified_issue(%s::jsonb,%s::uuid,'paired')",
                                  Jsonb(quote), job['lease'])
                except SerializationFailure as error:
                    if error.sqlstate != '40001' or error.diag.sqlstate != '40001':
                        raise
                    if db.broken or db.info.transaction_status != TransactionStatus.INERROR:
                        raise UnresolvedResult(quote['executionId']) from error
                    db.rollback()
                    if db.broken or db.info.transaction_status != TransactionStatus.IDLE:
                        raise UnresolvedResult(quote['executionId']) from error
                    if attempt:
                        raise
                    continue
                if issued != expected:
                    raise ScopeRefusal('Personal quote issuer returned a different identity')
                try:
                    db.commit()
"""
    if text.count(old) != 1:
        raise ValueError('Expected exactly one certified issuer statement')
    text = text.replace(old, new)
    compile(text, str(target), 'exec')
    with target.open('x') as out:
        out.write(text)


if __name__ == '__main__':
    main()
