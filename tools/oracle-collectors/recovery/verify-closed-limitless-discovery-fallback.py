"""Use exact detector with deterministic chain heads and RPC errors."""
from argparse import ArgumentParser
from hashlib import sha256
import importlib.util
from pathlib import Path
import sys
import types
from urllib.error import HTTPError

parser = ArgumentParser(description=__doc__)
parser.add_argument('--stock', type=Path, required=True)
parser.add_argument('--patched', type=Path, required=True)
arguments = parser.parse_args()
public, drpc = 'https://public.fixture', 'https://drpc.fixture'
source = types.ModuleType('source')
source.BASE_DISCOVERY_FALLBACK = public
source.BASE_LEGACY_DISCOVERY = drpc
probe = types.ModuleType('trader_address_probe')
sys.modules.update(source=source, trader_address_probe=probe)

def digest(height):
    return f'0x{height:064x}'

def header(method, selector, transactions, *, endpoint):
    assert (method, transactions) == ('eth_getBlockByNumber', False)
    height = heads[endpoint] if selector == 'latest' else int(selector, 16)
    assert height <= heads[endpoint], (height, heads)
    return {'number': hex(height), 'hash': digest(height), 'timestamp': hex(height * 2)}

def logs(low, high, wallets, *, endpoint):
    assert high <= heads[endpoint]
    requests.append((endpoint, low, high))
    reply = replies.get(endpoint, [])
    if isinstance(reply, Exception):
        raise reply
    return reply

source.rpc = header
probe.base_logs = logs

def load(path, expected):
    assert sha256(path.read_bytes()).hexdigest() == expected
    spec = importlib.util.spec_from_file_location('detector', path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    mod.time = types.SimpleNamespace(monotonic=lambda: 60)
    return mod.BaseDetection

old = load(arguments.stock, '5bb5250a27232a907b822713e16cec0b706000ba7700374396044c957ac94881')
new = load(arguments.patched, '1c3fb4d077e293cc8d48c242d4bc01cce834c430c9aa3ec190651556a35d65c5')

def detector(cls):
    reports.clear()
    requests.clear()
    replies.clear()
    return cls('wallet-fixture', reports.append, cursor=100, cursor_hash=digest(100))

heads, requests, replies, reports = {}, [], {}, []
heads.update({public: 100, drpc: 130})
stock = detector(old)
assert stock.scan() is None and not requests
patched = detector(new)
assert patched.scan() == (130, [])
assert requests == [(drpc, 101, 130)]
assert patched.cursor == 100
patched.acknowledge()
assert patched.cursor == 130 and patched.cursor_hash == digest(130)

heads.update({public: 140, drpc: 118})
failed = HTTPError(public, 429, 'limited', {'Retry-After': '17'}, None)
stock = detector(old)
replies[public] = failed
assert stock.scan() is None and stock.unread == (101, 140) and stock.cursor == 100
patched = detector(new)
replies[public] = failed
replies[drpc] = [{'blockNumber': hex(113), 'blockHash': digest(113)}]
assert patched.scan() == (118, replies[drpc])
assert requests == [(public, 101, 140), (drpc, 101, 118)]
assert patched.range_signal_ms == {113: 226000}
assert reports[0]['retrySeconds'] == 17 and patched.available_at[public] == 77
assert patched.cursor == 100
patched.acknowledge()
assert patched.cursor == 118
heads[drpc] = 150
replies.pop(drpc)
assert patched.scan() == (150, [])
assert requests[-1] == (drpc, 119, 150)
patched.acknowledge()
assert patched.cursor == 150

heads.update({public: 150, drpc: 124})
patched = detector(new)
replies[public] = ValueError('bad RPC response')
replies[drpc] = [{'blockNumber': hex(125), 'blockHash': digest(125)}]
assert patched.scan() is None
assert patched.cursor == 100 and patched.cursor_hash == digest(100)
assert patched.unread == (101, 125)  # Existing wide-range retry narrows only the upper bound.
assert requests == [(public, 101, 150), (drpc, 101, 124)]
assert patched.scan() is None and len(requests) == 2  # both cooldowns honored
patched.available_at.clear()
replies[drpc] = []
assert patched.scan() == (124, [])
assert requests[-1] == (drpc, 101, 124)
patched.acknowledge()
assert patched.cursor == 124

heads.update({public: 150, drpc: 99})
patched = detector(new)
replies[public] = failed
assert patched.scan() is None
assert patched.cursor == 100 and patched.unread == (101, 150)
assert requests == [(public, 101, 150)]

print('PASS: lagging primary fallback, bounded contiguous partial cut, log time after proof, Retry-After, invalid reply and no cursor skips')
