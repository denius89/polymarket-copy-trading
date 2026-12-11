"""One controlled C06 activation and recovery using the shipped checkpoint."""
from datetime import datetime, timedelta, timezone
from importlib.util import module_from_spec, spec_from_file_location
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from unittest.mock import patch
from uuid import uuid4


def load(name, file):
    spec = spec_from_file_location(name, file)
    module = module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def digest(number):
    return "0x" + format(number, "064x")


def refuse(action, reason):
    try:
        action()
    except ValueError as error:
        assert reason in str(error), error
    else:
        raise AssertionError("Expected activation refusal")


directory = Path(__file__).resolve().parent
activation = load("prepare_activation", directory / "prepare-activation.py")
checkpoint_engine = load("checkpoint", Path(sys.argv[1]))
identity = dict(zip(activation.IDENTITY, [str(uuid4()) for _ in activation.IDENTITY], strict=True))
identity["wallet"] = "0x" + "1" * 40
clock = datetime(2026, 12, 11, 12, 0, 0, 600000, tzinfo=timezone.utc)
profile = identity | {
    "requestId": str(uuid4()), "venue": "limitless", "writerRole": "limitless_buy_writer_" + "a" * 32,
    "fixedDebit": {"n": "10", "d": "1"}, "sessionExpiresAt": (clock + timedelta(hours=1)).isoformat(),
}
current = identity | {"maxBuyDebitMicros": "10000000", "activatedAt": clock.isoformat()}

with TemporaryDirectory() as work:
    private = Path(work).resolve()
    record = private / (profile["requestId"] + ".json")
    checkpoint = private / (profile["sessionId"] + ".json")
    config = {
        "runId": profile["runId"], "serverAddress": "10.0.0.1", "pgServiceFile": "/unused",
        "writerService": "fixture_writer", "checkpointDirectory": str(private),
        "activationDirectory": str(private), "allowNo": True, "runtimeGroup": "fixture",
    }
    heads = [31, 29]
    split_at = None
    queried = []

    def block(number, other=False):
        stamp = int(clock.timestamp()) + (number - 26) * 2
        return {"number": hex(number), "timestamp": hex(stamp),
                "hash": digest(number + (100 if other else 0)), "parentHash": digest(number - 1)}

    def witness(method, *args):
        queried.append((method, *args))
        if method == "eth_chainId":
            return "0x2105", "0x2105"
        target = args[0]
        if target == "finalized":
            return tuple(block(head) for head in heads)
        height = int(target, 16)
        return block(height), block(height, other=split_at == height)

    def prepare(receipt=current, request=profile):
        return activation.prepare(request, config, receipt, record, checkpoint, witness)

    # The fixture account has no root role. Only the file-owner validation is
    # replaced; the current-scope proof, two witnesses and storage logic are real.
    with patch.object(activation, "read_regular", lambda path: json.loads(path.read_text())):
        bad_owner = current | {"ownerId": str(uuid4())}
        refuse(lambda: prepare(bad_owner), "writer scope")
        assert not record.exists() and not queried

        split_at = 29
        refuse(prepare, "witnesses disagree")
        assert not record.exists()
        split_at = None

        first, created = prepare()
        assert created and record.stat().st_mode & 0o777 == 0o600
        assignment = first["writerServices"][profile["writerRole"]]
        anchor = assignment["activationAnchor"]
        assert anchor == {"chainId": 8453, "number": "25", "hash": digest(25)}
        assert assignment["discoveryBlock"] == 25
        assert block(26)["timestamp"] == hex(int(clock.timestamp()))

        scope = identity | {"activationAnchor": anchor}
        progress = checkpoint_engine.Checkpoint(checkpoint, scope, 25, witness, lambda _: None,
                                                activation_anchor=(anchor["hash"], clock.timestamp()))
        with progress.lock():
            assert progress.resume() == 25
        before = record.read_bytes(), checkpoint.read_bytes()
        heads[:] = 44, 43
        count = len(queried)
        repeated, created = prepare()
        assert repeated == first and not created and len(queried) == count
        with progress.lock():
            assert progress.resume() == 25
        assert before == (record.read_bytes(), checkpoint.read_bytes())

        record.unlink()
        refuse(prepare, "Existing checkpoint")
        assert checkpoint.read_bytes() == before[1]

print(json.dumps({"sameC06": True, "foreignScopeDenied": True, "disagreementDenied": True,
                  "sameSecondNeverSkipped": True, "anchor": 25, "checkpointReopened": True,
                  "repeatByteIdentical": True, "lostAssignmentWithCheckpointDenied": True,
                  "networkOrFinancialWrites": False}))
