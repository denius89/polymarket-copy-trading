#!/usr/bin/env python3
"""Emit a narrowly scoped, transactional upgrade for an installed owner bridge."""

from pathlib import Path
import subprocess
import sys


root = Path(__file__).resolve().parent
sql = subprocess.check_output([sys.executable, str(root / "build-install.py")], text=True)
start = sql.index("CREATE FUNCTION polygon_pair_activity.read_confirmed(")
end = sql.index("END $read$;", start) + len("END $read$;")

print(r"""\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='30s';
SELECT set_config('polygon_pair_activity.expected_system', :'dedicated_system_id', true) \gset
DO $guard$
BEGIN
 IF session_user<>'postgres'
   OR polygon_prefix_replay.dedicated_scope_valid(current_setting('polygon_pair_activity.expected_system')) IS DISTINCT FROM true
   OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
   OR EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database() AND usename<>'postgres')
   OR (SELECT valid FROM polygon_pair_activity.reader_acl) IS DISTINCT FROM true
   OR (SELECT encode(sha256(convert_to(prosrc,'UTF8')),'hex')
       FROM pg_proc WHERE oid=to_regprocedure('polygon_pair_activity.read_confirmed(uuid,uuid)'))
       IS DISTINCT FROM 'eccc1aa684dcfd25f8209ccb32c24a2f47d10870c4002923dc38229bd1d51b02'
 THEN RAISE EXCEPTION 'Installed closed account bridge or its isolation changed' USING ERRCODE='42501'; END IF;
END $guard$;
""")
print("CREATE OR REPLACE" + sql[start + len("CREATE"):end])
print(r"""DO $guard$
BEGIN
 IF (SELECT valid FROM polygon_pair_activity.reader_acl) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'Reader privileges changed' USING ERRCODE='42501'; END IF;
END $guard$;
\if :apply
COMMIT;
\else
ROLLBACK;
\endif
""")
