"""Handle the server-confirmed issuer timeout without retry or unknown writes."""
from hashlib import sha256
from pathlib import Path
import sys


def main():
    source, target = map(Path, sys.argv[1:])
    original = source.read_bytes()
    if sha256(original).hexdigest() != 'ac0d3f8ae8453a13999cc6895edac632bf746c577debbe71c7df53eb3a3a63cb':
        raise ValueError('Unexpected closed quote adapter with shared turn')
    text = original.decode()
    needle = """                except SerializationFailure as error:
                    if error.sqlstate != '40001' or error.diag.sqlstate != '40001':
                        raise
                    if db.broken or db.info.transaction_status != TransactionStatus.INERROR:
"""
    replacement = """                except QueryCanceled as error:
                    if (error.sqlstate != '57014' or error.diag.sqlstate != '57014'
                            or db.broken or db.info.transaction_status != TransactionStatus.INERROR):
                        raise UnresolvedResult(quote['executionId']) from error
                    db.rollback()
                    if db.broken or db.info.transaction_status != TransactionStatus.IDLE:
                        raise UnresolvedResult(quote['executionId']) from error
                    raise Skip('PERSONAL_QUOTE_EXPIRED') from None
""" + needle
    if text.count(needle) != 1:
        raise ValueError('Expected exactly one issuer rollback handler')
    text = text.replace(needle, replacement)
    compile(text, str(target), 'exec')
    with target.open('x') as out:
        out.write(text)


if __name__ == '__main__':
    main()
