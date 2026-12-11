"""Write already expired ranges ahead of one fresh, witnessed closed run."""
from argparse import ArgumentParser
from datetime import timedelta
import json
from pathlib import Path
import runpy
import signal
import sqlite3
import time

import psycopg
from psycopg.types.json import Jsonb


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--retained-runner", type=Path, required=True)
    parser.add_argument("--seconds", type=int, required=True)
    options = parser.parse_args()
    if not 60 <= options.seconds <= 1700:
        parser.error("Expected a bounded archival run")
    runtime = runpy.run_path(str(options.retained_runner), run_name="closed_expired_publish")
    baseline = runtime["baseline"]
    runtime["verify_target"]()
    root = runtime["ROOT"]
    if options.retained_runner.parent.resolve(strict=True) != root:
        raise RuntimeError("Unexpected retained runner")
    publisher, target = runtime["PUBLISHER"], runtime["TARGET"]
    cutoff = baseline.now() + timedelta(seconds=options.seconds + 20)
    end = time.monotonic() + options.seconds
    for sig in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(sig, baseline.interrupt)
    spool = runtime["FEED"] / "tip/finalized.sqlite"
    saved = json.loads(baseline.psql("""
        SELECT jsonb_build_object('id',e.id,'wallet',e.wallet,'height',c.height,'hash',c.block_hash)
        FROM polygon_prefix_replay.fresh_source_epochs e JOIN demo_delivery.fresh_polygon_cursors c
         ON (c.run_id,c.wallet)=(e.source_run,e.wallet) WHERE e.singleton
    """))
    height, old_hash = saved["height"], saved["hash"]
    with sqlite3.connect(spool.as_uri() + "?mode=ro", uri=True, timeout=1) as journal:
        journal.execute("PRAGMA query_only=ON")
        previous = journal.execute("SELECT header FROM ingress_blocks WHERE height=?", (height,)).fetchone()
        if previous is None or json.loads(previous[0])["hash"] != old_hash:
            raise RuntimeError("Retained SQLite spool no longer matches the PostgreSQL cursor")
        published_stamp = int(json.loads(previous[0])["timestampSeconds"])
        try:
            baseline.psql(baseline.guarded(target) + f"ALTER ROLE {publisher} LOGIN VALID UNTIL "
                          + baseline.literal(cutoff.isoformat()) + ";")
            with psycopg.connect(host=str(runtime["SOCKET"]), dbname="shadow_v00", user=publisher,
                                 sslmode="disable", connect_timeout=3,
                                 options="-c statement_timeout=6000 -c lock_timeout=1500") as db:
                last_report = time.monotonic() - 10
                while time.monotonic() < end:
                    rows = journal.execute("""
                        SELECT height,header,logs,received_ms FROM ingress_blocks
                        WHERE height>? ORDER BY height LIMIT 16
                    """, (height,)).fetchall()
                    mature = []
                    for row in rows:
                        if int(json.loads(row[1])["timestampSeconds"]) + 35 > time.time():
                            break
                        mature.append(row)
                    if mature:
                        blocks = [baseline.dispatchable(row, saved["wallet"]) for row in mature]
                        if blocks[0]["header"]["parentHash"] != old_hash:
                            raise RuntimeError("An archived range no longer extends its verified parent")
                        with db.transaction():
                            result, = db.execute(
                                "SELECT polygon_prefix_replay.publish_expired_epoch_range(%s::uuid,%s::jsonb)",
                                (saved["id"], Jsonb(blocks)),
                            ).fetchone()
                        height, old_hash = mature[-1][0], blocks[-1]["header"]["hash"]
                        if (int(result["height"]), result["hash"]) != (height, old_hash):
                            raise RuntimeError("Unexpected committed archive cursor")
                        published_stamp = int(blocks[-1]["header"]["timestampSeconds"])
                        if time.monotonic() >= last_report + 10:
                            print(json.dumps({"stage":"expired-range-published","height":height,
                                              "ageSeconds":round(time.time()-published_stamp,1)}), flush=True)
                            last_report = time.monotonic()
                    elif time.time() - published_stamp <= 55:
                        break
                    else:
                        time.sleep(.5)
        finally:
            baseline.psql(baseline.guarded(target) + f"ALTER ROLE {publisher} NOLOGIN;")
            print(json.dumps({"stage":"expired-publisher-stopped","height":height}), flush=True)


if __name__ == "__main__":
    main()
