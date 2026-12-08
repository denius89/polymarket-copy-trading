"""Use the real checkpoint and substitute deterministic external readers."""
from datetime import datetime, timezone
import importlib.util
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from threading import Event
from types import ModuleType, SimpleNamespace


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def fake(name, **kwargs):
    module = ModuleType(name)
    for key, value in kwargs.items():
        setattr(module, key, value)
    sys.modules[name] = module


timestamp = 1767225600
activation = datetime.fromtimestamp(timestamp, timezone.utc)
now = datetime.fromtimestamp(timestamp + 80, timezone.utc)
hash_anchor, hash_saved, hash_tip = ("0x" + code * 64 for code in ("a", "b", "c"))
anchor = {"chainId": 8453, "number": "120", "hash": hash_anchor}
wallet = "0x" + "e" * 40
identity = {
    key: f"00000000-0000-0000-0000-{value:012d}"
    for value, key in enumerate(("sessionId", "ownerId", "traderRevisionId", "settingsRevisionId", "runId"), 1)
}
identity["wallet"] = wallet
profile = identity | {
    "requestId": "00000000-0000-0000-0000-000000000006",
    "writerRole": "limitless_buy_writer_" + "1" * 32,
    "venue": "limitless",
    "fixedDebit": {"n": "5", "d": "1"},
    "sessionExpiresAt": datetime.fromtimestamp(timestamp + 600, timezone.utc).isoformat(),
}
observed = []
queued = []
confirmed = []
pending = []


class FixtureClock(datetime):
    @classmethod
    def now(cls, tz):
        assert tz is timezone.utc
        return now


class Database:
    def __enter__(self):
        return self

    def __exit__(self, *_):
        pass

    def execute(self, query, *_):
        if query.startswith("SELECT current_database"):
            return SimpleNamespace(fetchone=lambda: ("shadow_v00", "10.0.0.1", profile["writerRole"]))
        if query.startswith("SELECT polygon.closed_limitless_runtime_scope"):
            return SimpleNamespace(fetchone=lambda: (identity | {
                "activatedAt": activation.isoformat(),
                "maxBuyDebitMicros": "5000000",
            },))
        assert query == "SET TRANSACTION ISOLATION LEVEL SERIALIZABLE"

    def rollback(self):
        pass


def header(method, selector, transactions, *, endpoint):
    assert method == "eth_getBlockByNumber" and transactions is False
    assert endpoint in ("second", "fallback")
    height = 152 if selector == "finalized" else int(selector, 16)
    digest, stamp = {
        120: (hash_anchor, timestamp),
        123: (hash_saved, timestamp + 10),
        152: (hash_tip, timestamp + 82),
    }[height]
    observed.append((selector, endpoint))
    return {"number": hex(height), "hash": digest, "timestamp": hex(stamp)}


def scan(adapter, trader_wallet, stop, deadline, report, **options):
    assert trader_wallet == wallet
    assert adapter.scope.wallet == wallet
    assert deadline > 0
    events = ((124, timestamp + 12), (152, timestamp + 82))
    scan_args.append(options)
    # Mirror the stock source filter by block time and the scanner's short
    # initial tip batch when no starting cursor is passed.
    cursor = options["discovery_cursor"]
    minimum = 152 - 16 if cursor is None else cursor
    for height, seconds in events:
        if height>minimum and seconds*1000>=options["started_ms"]:
            queued.append(height)
    with_lock = checkpoint.Checkpoint(path, {}, 120, lambda *_: (), lambda _: None)
    try:
        with with_lock.lock():
            raise AssertionError("scanner launched outside the checkpoint lock")
    except BlockingIOError:
        pass
    scan_complete.set()
    assert stop.wait(3)


def write_finality(record, state, proof):
    assert record in pending
    pending.remove(record)
    finalized.append((record["operationId"], state, proof))


def drain_only(adapter, stop, report, *, stop_after_first):
    assert stop_after_first is False
    assert not queued and not scan_args
    checkpoint_lock = checkpoint.Checkpoint(path, {}, 120, lambda *_: (), lambda _: None)
    try:
        with checkpoint_lock.lock():
            raise AssertionError("Finalizer launched outside checkpoint lock")
    except BlockingIOError:
        pass
    assert not hasattr(adapter, "submit") and not hasattr(adapter, "record_skip")
    for record in adapter.pending():
        adapter.finalize(record, record["expectedState"], "fixed evidence")
    assert not adapter.pending() and stop.is_set()


def finalize(adapter, stop, report, *, stop_after_first):
    assert scan_complete.wait(3)
    confirmed.append((stop_after_first, queued[0]))
    if stop_after_first:
        stop.set()


runner_path = Path(sys.argv[1]).resolve()
checkpoint = load("closed_limitless_checkpoint", Path(sys.argv[2]).resolve())
fake("book_engine", q=lambda amount: str(amount))
fake("source", RPC=("unused", "second"), BASE_DISCOVERY_FALLBACK="fallback", rpc=header)
fake("psycopg", connect=lambda **_: Database())
fake(
    "personal_limitless_worker",
    PersonalLimitless=lambda scope, db, waiting: SimpleNamespace(scope=scope, pending=lambda: list(pending), waiting=waiting, finalize=write_finality),
    PersonalScope=lambda *args: SimpleNamespace(wallet=args[4]),
    finalize_buys=finalize,
    run_limitless=scan,
)
entry = load("closed_demo_live_entry_fixture", runner_path)
entry.datetime = FixtureClock
entry.ready = lambda venue: None
entry.signal = SimpleNamespace(SIGINT=2, SIGTERM=15, signal=lambda *_: None)


with TemporaryDirectory() as temporary:
    directory = Path(temporary).resolve()
    path = directory / "checkpoint.json"
    service = directory / "pg_service.conf"
    service.touch(mode=0o600)
    scoped = {
        "writer": "fixture_writer",
        "discoveryBlock": 120,
        "allowNo": True,
        "checkpointFile": str(path),
        "activationAnchor": anchor,
    }
    scope = identity | {"activationAnchor": anchor}
    original = json.dumps({"scope": scope, "height": 123, "hash": hash_saved})
    path.write_text(original)
    path.chmod(0o600)
    policy = {
        "venue": "limitless", "runId": identity["runId"], "serverAddress": "10.0.0.1",
        "pgServiceFile": str(service), "writerServices": {profile["writerRole"]: scoped},
        "seconds": 1800,
    }
    entry.read_operator = lambda file: policy if file.name == "venue-runtime.json" else profile

    def run(*flags):
        global scan_complete
        scan_complete = Event()
        observed.clear()
        queued.clear()
        confirmed.clear()
        scan_args.clear()
        sys.argv = ["fixture", "profile.json", *flags]
        assert entry.main() == 0
        assert set(observed) == {
            (selector, endpoint)
            for selector in ("finalized", hex(120), hex(123))
            for endpoint in ("second", "fallback")
        }
        assert path.read_text() == original

    def rejected(error, *flags):
        try:
            run(*flags)
        except error:
            assert not scan_args and not confirmed
        else:
            raise AssertionError("Unsafe mode accepted")

    scan_args = []
    run()
    assert scan_args[0]["discovery_cursor"] == 123
    assert scan_args[0]["discovery_hash"] == hash_saved
    assert scan_args[0]["started_ms"] == timestamp*1000
    assert callable(scan_args[0]["range_processed"])
    assert queued == [124, 152]
    assert confirmed == [(False, 124)]

    run("--fresh-limitless")
    assert scan_args[0]["discovery_cursor"] is None
    assert scan_args[0]["discovery_hash"] is None
    assert scan_args[0]["started_ms"] == (timestamp+80)*1000
    assert scan_args[0]["range_processed"] is None
    assert queued == [152]
    assert confirmed == [(True, 152)]

    run("--check", "--fresh-limitless")
    assert not scan_args and not confirmed
    pending.append({"fixture": "historical"})
    rejected(ValueError, "--fresh-limitless")
    pending.clear()
    policy["seconds"] = 1801
    rejected(SystemExit, "--fresh-limitless")
    policy["seconds"] = 1800
    rejected(SystemExit, "--fresh-limitless", "--persistent-limitless")
    del scoped["activationAnchor"]
    rejected(ValueError, "--fresh-limitless")
    scoped["activationAnchor"] = anchor
    path.unlink()
    rejected(ValueError, "--fresh-limitless")


    path.write_text(original)
    path.chmod(0o600)
    finalized = []
    worker = sys.modules["personal_limitless_worker"]
    worker.finalize_buys = drain_only
    pending[:] = [{"operationId": "buy:fixed1", "expectedState": "confirmed"},
                  {"operationId": "buy:fixed2", "expectedState": "reverted"}]
    original_stat=path.stat()
    run("--finalize-pending-limitless", "--check")
    assert len(pending) == 2 and not finalized
    run("--finalize-pending-limitless")
    assert not pending
    assert finalized == [("buy:fixed1", "confirmed", "fixed evidence"),
                         ("buy:fixed2", "reverted", "fixed evidence")]
    run("--finalize-pending-limitless")
    assert len(finalized) == 2
    assert path.read_text() == original and original_stat.st_mtime_ns == path.stat().st_mtime_ns
    rejected(SystemExit, "--finalize-pending-limitless", "--fresh-limitless")

    def blocks_on_finality(adapter, stop, report, *, stop_after_first):
        assert adapter.pending() == pending and stop.wait(2)
        try:
            adapter.finalize(pending[0], "confirmed", "late evidence")
        except entry.FinalityWindowClosed:
            raise
        raise AssertionError("Worker accepted finality after cutoff")

    pending[:] = [{"operationId": "buy:late", "expectedState": "confirmed"}]
    from threading import Timer
    entry.Timer = lambda _, callback: Timer(0.01, callback)
    assert entry.drain_limitless_pending(
        worker.PersonalLimitless(None, None, Event()), Event(), lambda *_: None, 15, blocks_on_finality
    ) == 3
    assert len(pending) == 1 and len(finalized) == 2
    def changed(adapter, stop, report, *, stop_after_first):
        pending.append({"operationId": "buy:other"})
        adapter.pending()
        raise AssertionError("Worker accepted a new operation")
    try:
        entry.drain_limitless_pending(
            worker.PersonalLimitless(None, None, Event()), Event(), lambda *_: None, 15, changed
        )
    except RuntimeError as err:
        assert "changed" in str(err)
    else:
        raise AssertionError("Expected new operation rejection")
    assert len(finalized) == 2
print("PASS: original/fresh modes plus drain only, same historical cursor and mtime, confirmed/reverted, repeat, deadline and changed operation refusal")
