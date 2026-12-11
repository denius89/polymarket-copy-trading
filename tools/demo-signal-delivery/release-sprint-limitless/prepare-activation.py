"""Prepare the missing Limitless activation anchor from the current C06 writer."""
from argparse import ArgumentParser
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from fractions import Fraction
import grp
from ipaddress import IPv4Address
import json
import os
from pathlib import Path
import re
import stat
from tempfile import NamedTemporaryFile
from urllib.request import Request, urlopen
from uuid import UUID

BASE = ("https://mainnet.base.org", "https://base-rpc.publicnode.com")
IDENTITY = ("sessionId", "ownerId", "traderRevisionId", "settingsRevisionId", "wallet", "runId")
PROFILE_FIELDS = set(IDENTITY) | {"requestId", "venue", "fixedDebit", "sessionExpiresAt", "writerRole"}
CONFIG_FIELDS = {"runId", "serverAddress", "pgServiceFile", "writerService",
                 "checkpointDirectory", "activationDirectory", "runtimeGroup", "allowNo"}
HASH = re.compile(r"0x[0-9a-f]{64}")
HEX = re.compile(r"0x(?:0|[1-9a-f][0-9a-f]{0,15})")


def canonical_id(value):
    return isinstance(value, str) and str(UUID(value)) == value and UUID(value).int != 0


def parse_time(value):
    instant = datetime.fromisoformat(value)
    if instant.utcoffset() is None:
        raise ValueError("Expected a timezone-aware C06 timestamp")
    return instant


def validated_scope(profile, current):
    if (set(profile) != PROFILE_FIELDS or profile["venue"] != "limitless"
            or any(not canonical_id(profile[key]) for key in (*IDENTITY[:4], "runId", "requestId"))
            or not re.fullmatch(r"0x[0-9a-f]{40}", profile["wallet"])
            or not re.fullmatch(r"limitless_buy_writer_[0-9a-f]{32}", profile["writerRole"])):
        raise ValueError("Invalid closed Limitless activation profile")
    fixed = profile["fixedDebit"]
    if set(fixed) != {"n", "d"} or any(not re.fullmatch(r"[1-9][0-9]{0,17}", fixed[k]) for k in fixed):
        raise ValueError("Invalid C06 debit")
    micros = Fraction(int(fixed["n"]), int(fixed["d"])) * 1_000_000
    expected = {key: profile[key] for key in IDENTITY} | {"maxBuyDebitMicros": str(micros)}
    if (micros.denominator != 1 or not isinstance(current, dict)
            or set(current) != set(expected) | {"activatedAt"}
            or any(current[key] != value for key, value in expected.items())):
        raise ValueError("The live writer scope differs from the C06 profile")
    activated = parse_time(current["activatedAt"])
    if activated >= parse_time(profile["sessionExpiresAt"]):
        raise ValueError("Invalid C06 activation window")
    return activated


def header(value, number=None):
    if not isinstance(value, dict):
        raise ValueError("Base witness did not return a block")
    if (not all(isinstance(value.get(key), str) and HEX.fullmatch(value[key])
                for key in ("number", "timestamp"))
            or not all(isinstance(value.get(key), str) and HASH.fullmatch(value[key])
                       for key in ("hash", "parentHash"))):
        raise ValueError("Malformed Base header")
    height, timestamp = int(value["number"], 16), int(value["timestamp"], 16)
    if not 0 < height < 2**53 or not 0 < timestamp < 2**53 or (number is not None and height != number):
        raise ValueError("Unexpected Base header")
    return height, timestamp, value["hash"], value["parentHash"]


def agree(witness, height):
    blocks = [header(block, height) for block in witness("eth_getBlockByNumber", hex(height), False)]
    if len(blocks) != 2 or blocks[0] != blocks[1]:
        raise ValueError("Base witnesses disagree on the canonical block")
    return blocks[0]


def choose_anchor(witness, activated):
    """Choose a shared finalized block strictly before the first C06 second."""
    if tuple(witness("eth_chainId")) != ("0x2105", "0x2105"):
        raise ValueError("Expected two independent Base witnesses")
    replies = [header(block) for block in witness("eth_getBlockByNumber", "finalized", False)]
    if len(replies) != 2:
        raise ValueError("Expected two finality witnesses")
    cutoff = int(activated.timestamp())
    low, high = 1, min(block[0] for block in replies)
    top = agree(witness, high)
    if any(f[0] == high and f != top for f in replies):
        raise ValueError("Base finalized boundary changed")
    if top[1] < cutoff:
        chosen = top
    else:
        chosen, following = None, top
        while low < high:
            middle = (low + high) // 2
            block = agree(witness, middle)
            if block[1] < cutoff:
                chosen, low = block, middle + 1
            else:
                following, high = block, middle
        if chosen is None or following[0] != chosen[0] + 1 or following[3] != chosen[2]:
            raise ValueError("Base pre-activation boundary could not be verified")
        if agree(witness, following[0]) != following or agree(witness, chosen[0]) != chosen:
            raise ValueError("Base pre-activation boundary changed")
    return {"chainId": 8453, "number": str(chosen[0]), "hash": chosen[2]}


def read_regular(path):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            raise ValueError("Expected an operator-owned activation file")
        data = stream.read(16385)
    if len(data) > 16384:
        raise ValueError("Activation file exceeded its size limit")
    return json.loads(data)


def protected(path, *, directory=False):
    if not path.is_absolute() or path.resolve(strict=True) != path:
        raise ValueError("Expected an exact operator path")
    for item in (path, *path.parents) if directory else path.parents:
        info = item.stat()
        if info.st_uid != 0 or info.st_mode & 0o022 or not stat.S_ISDIR(info.st_mode):
            raise ValueError("Expected an operator-managed path")


def rpc_endpoint(endpoint, method, params):
    request = Request(endpoint, data=json.dumps({
        "jsonrpc": "2.0", "id": 1, "method": method, "params": params,
    }).encode(), headers={"Content-Type": "application/json", "User-Agent": "Shadow-demo/1"})
    with urlopen(request, timeout=5) as response:
        payload = response.read(65_537)
    if len(payload) > 65_536:
        raise ValueError("Base response exceeded its size limit")
    reply = json.loads(payload)
    if reply.get("id") != 1 or "result" not in reply or "error" in reply:
        raise ValueError("Base witness did not confirm the requested read")
    return reply["result"]


def read_scope(config, profile):
    from psycopg import connect

    address = IPv4Address(config["serverAddress"])
    service = Path(config["pgServiceFile"])
    protected(service)
    info = service.stat()
    if (not address.is_private or info.st_uid != 0 or info.st_mode & 0o077
            or not stat.S_ISREG(info.st_mode)):
        raise ValueError("Expected a private database service file and endpoint")
    os.environ["PGSERVICEFILE"] = str(service)
    with connect(service=config["writerService"], connect_timeout=3,
                 options="-c statement_timeout=5000 -c lock_timeout=1000") as db:
        db.execute("SET TRANSACTION ISOLATION LEVEL SERIALIZABLE")
        observed = db.execute("SELECT current_database(),host(inet_server_addr()),session_user").fetchone()
        if observed != ("shadow_v00", str(address), profile["writerRole"]):
            raise ValueError("Closed Limitless writer identity mismatch")
        [scope] = db.execute("SELECT polygon.closed_limitless_runtime_scope(%s::uuid)",
                             (profile["sessionId"],)).fetchone()
        db.rollback()
    return scope


def prepare(profile, config, current, destination, checkpoint, witness, *, group_id=None):
    if (set(config) != CONFIG_FIELDS or profile["runId"] != config["runId"]
            or not re.fullmatch(r"[a-z][a-z0-9_]{1,59}", config["writerService"])
            or type(config["allowNo"]) is not bool):
        raise ValueError("Invalid private Limitless activation configuration")
    activated = validated_scope(profile, current)
    route = {"writer": config["writerService"], "allowNo": config["allowNo"],
             "checkpointFile": str(checkpoint)}
    stable = {"requestId": profile["requestId"], "sessionId": profile["sessionId"],
              "runId": profile["runId"], "activatedAt": activated.isoformat()}
    role = profile["writerRole"]

    def existing():
        result = read_regular(destination)
        if set(result) != set(stable) | {"writerServices"} or any(result[k] != v for k, v in stable.items()):
            raise ValueError("Saved activation belongs to another request")
        [entry] = result["writerServices"]
        seat = result["writerServices"][entry]
        anchor = seat["activationAnchor"]
        if (entry != role or set(seat) != set(route) | {"activationAnchor", "discoveryBlock"}
                or any(seat[k] != v for k, v in route.items())
                or set(anchor) != {"chainId", "number", "hash"} or anchor["chainId"] != 8453
                or type(seat["discoveryBlock"]) is not int or not 0 < seat["discoveryBlock"] < 2**53
                or anchor["number"] != str(seat["discoveryBlock"]) or not HASH.fullmatch(anchor["hash"])):
            raise ValueError("Saved activation differs from the assigned writer")
        return result

    try:
        return existing(), False
    except FileNotFoundError:
        if os.path.lexists(checkpoint):
            raise ValueError("Existing checkpoint requires its original admitted anchor") from None
    anchor = choose_anchor(witness, activated)
    entry = route | {"activationAnchor": anchor, "discoveryBlock": int(anchor["number"])}
    result = stable | {"writerServices": {role: entry}}
    try:
        with NamedTemporaryFile(mode="w", dir=destination.parent, prefix=".limitless-", delete=False) as output:
            temporary = Path(output.name)
            json.dump(result, output, sort_keys=True, separators=(",", ":"))
            output.write("\n")
            output.flush()
            if group_id is not None:
                os.fchown(output.fileno(), 0, group_id)
                os.fchmod(output.fileno(), 0o640)
            os.fsync(output.fileno())
        try:
            os.link(temporary, destination, follow_symlinks=False)
        except FileExistsError:
            return existing(), False
        parent = os.open(destination.parent, os.O_DIRECTORY)
        try:
            os.fsync(parent)
        finally:
            os.close(parent)
        return result, True
    finally:
        if "temporary" in locals():
            temporary.unlink(missing_ok=True)


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("profile", type=Path)
    parser.add_argument("config", type=Path)
    args = parser.parse_args()
    if os.geteuid() != 0:
        parser.error("Use the existing closed activation operator")
    for path in (args.profile, args.config):
        protected(path)
    profile, config = read_regular(args.profile), read_regular(args.config)
    if (set(config) != CONFIG_FIELDS or set(profile) != PROFILE_FIELDS
            or not canonical_id(profile["requestId"]) or not canonical_id(profile["sessionId"])):
        parser.error("Expected the closed C06 profile and operator settings")
    activation_directory = Path(config["activationDirectory"])
    protected(activation_directory, directory=True)
    checkpoint_directory = Path(config["checkpointDirectory"])
    if not checkpoint_directory.is_absolute() or checkpoint_directory.resolve(strict=True) != checkpoint_directory:
        raise ValueError("Expected the exact private runtime state directory")
    destination = activation_directory / (profile["requestId"] + ".json")
    checkpoint = checkpoint_directory / (profile["sessionId"] + ".json")
    group = grp.getgrnam(config["runtimeGroup"])
    if group.gr_gid == 0:
        raise ValueError("Expected the dedicated closed runtime group")
    current = read_scope(config, profile)
    with ThreadPoolExecutor(max_workers=2) as pool:
        def witness(method, *params):
            jobs = [pool.submit(rpc_endpoint, endpoint, method, params) for endpoint in BASE]
            return tuple(job.result() for job in jobs)

        _, created = prepare(profile, config, current, destination, checkpoint, witness,
                             group_id=group.gr_gid)
    print(json.dumps({"stage": "limitless-activation-anchor", "status": "prepared" if created else "existing"}))


if __name__ == "__main__":
    main()
