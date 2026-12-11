"""Extend a bounded reader window while retaining the original SQLite segment."""

import argparse
from contextlib import closing
from datetime import datetime, timezone
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import sqlite3
import stat
import sys


INGRESS_SHA256 = "8d9bd73e437dd00dad90e3832c8e95b98365eaf69ab87d308bf5f6fbb2ac559d"


def retained_checkpoint(spool, wallet):
    if spool.is_symlink() or spool.resolve(strict=True) != spool:
        raise ValueError("Expected the original SQLite segment")
    info = spool.parent.stat()
    if not stat.S_ISREG(spool.stat().st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise ValueError("Expected a private retained segment owned by the reader")
    with closing(sqlite3.connect(spool.as_uri() + "?mode=ro", uri=True, timeout=1)) as db:
        db.execute("PRAGMA query_only=ON")
        db.execute("BEGIN")
        who, anchor, anchor_hash, height, block_hash = db.execute(
            "SELECT wallet,anchor_height,anchor_hash,height,hash FROM ingress_cursor WHERE singleton=1"
        ).fetchone()
        acknowledged, = db.execute("SELECT height FROM ingress_ack WHERE singleton=1").fetchone()
        count, first, last = db.execute("SELECT count(*),min(height),max(height) FROM ingress_blocks").fetchone()
        newest = db.execute("SELECT header FROM ingress_blocks WHERE height=?", (height,)).fetchone()
    if who != wallet or not anchor <= acknowledged <= height or not newest:
        raise ValueError("The checkpoint belongs to a different or incomplete reader segment")
    if (count != height - first + 1 or last != height
            or first not in (max(anchor + 1, acknowledged), acknowledged + 1)):
        raise ValueError("The retained segment is discontinuous")
    header = json.loads(newest[0])
    if header["number"] != str(height) or header["hash"] != block_hash:
        raise ValueError("Checkpoint does not match the retained tip")
    return anchor, anchor_hash, height, block_hash, acknowledged


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", type=Path, required=True)
    parser.add_argument("--spool", type=Path, required=True)
    parser.add_argument("--anchor", type=Path, required=True)
    parser.add_argument("--wallet", required=True)
    parser.add_argument("--until", type=datetime.fromisoformat, required=True)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    if args.until.tzinfo is None:
        parser.error("Expected a timezone-aware cutoff")
    remaining = (args.until - datetime.now(timezone.utc)).total_seconds()
    if not 15 <= remaining <= 1800:
        parser.error("Expected a remaining window of 15 to 1,800 seconds")
    program = args.runtime.resolve(strict=True) / "closed_polygon_ingress.py"
    if sha256(program.read_bytes()).hexdigest() != INGRESS_SHA256:
        raise ValueError("Retained Polygon ingress does not match the pinned definition")

    sys.path.insert(0, str(program.parent))
    import closed_polygon_ingress as ingress

    if (ingress.MAX_BLOCKS, ingress.BATCH_BLOCKS) != (4096, 16):
        raise ValueError("Unexpected ingress bounds")
    anchor, anchor_hash, height, block_hash, acknowledged = retained_checkpoint(args.spool, args.wallet)
    header = ingress.anchor_header(args.anchor)
    if (header["number"], header["hash"]) != (str(anchor), anchor_hash):
        raise ValueError("Anchor file does not match the retained segment")
    ingress.MAX_BLOCKS = max(ingress.MAX_BLOCKS, height - acknowledged
                             + (math.ceil(remaining) + 2) * ingress.BATCH_BLOCKS)
    print(json.dumps({"stage": "retained-polygon-reader", "checkpoint": height,
                      "checkpointHash": block_hash, "firstPending": height + 1,
                      "acknowledged": acknowledged, "blockCapacity": ingress.MAX_BLOCKS,
                      "until": args.until.isoformat(), "check": args.check}), flush=True)
    if not args.check:
        sys.argv = [str(program), str(args.anchor), str(args.spool),
                    "--until", args.until.isoformat(), "--wallet", args.wallet]
        ingress.main()


if __name__ == "__main__":
    main()
