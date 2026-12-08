#!/usr/bin/env python3
"""Build a closed-role series projection from the pinned native projection."""
from hashlib import sha256
from pathlib import Path
import sys

root = Path(__file__).resolve().parent
native = (root.parent / 'recent-confirmed-buys.sql').read_bytes()
expected = 'c9dbe857c6a02df7f1fb1486e4a0f8869e0fb9b6d92e7f2ee2e17422b485e38b'
if sha256(native).hexdigest() != expected:
    sys.exit('Native projection changed. Review before rebuilding the bridge.')

source = native.decode()
start = source.index('DECLARE auth jsonb;')
guard = source.index(' IF NOT EXISTS(SELECT FROM polygon_prefix_replay.fresh_epoch_installation', start)
declare = source[start:source.index('\nBEGIN\n', start)].replace('DECLARE auth jsonb; sid uuid;', 'DECLARE')
declare += """
        evidence record; signal_ids bigint[]:=ARRAY[]::bigint[]; execution_ids uuid[]:=ARRAY[]::uuid[];
        recent_rows jsonb:='[]'::jsonb; account_state jsonb; projected_account jsonb;"""
body = source[guard:source.index('\nEND $$;', guard)]
prefix, after = body.split(' SELECT s.* INTO pinned\n')
prefix = prefix.replace('paper-recent-confirmed-buys-v1', 'paper-closed-pair-activity-v1')
body = prefix + (root / 'account-read.sql').read_text() + (root / 'series-pins.sql').read_text()
body += after[after.index(' SELECT * INTO source'):]
body = body.replace(' IF NOT FOUND THEN RETURN result; END IF;', ' IF NOT FOUND THEN CONTINUE; END IF;')
body = body.replace(" IF (purchase.market_binding->>'conditionId'", " title:=NULL; outcome:=NULL;\n IF (purchase.market_binding->>'conditionId'")

archive_return = "   RETURN result;\n END IF;\n\n SELECT count(*) n,live_buy_core.sumq"
if body.count(archive_return) != 1:
    sys.exit('Native archive handoff changed. Review before rebuilding the bridge.')
body = body.replace(archive_return, " END IF;\n\n SELECT count(*) n,live_buy_core.sumq")
body = body.replace(
    " -- Suppress this row only when the archive can project the exact same\n"
    " -- execution under its real observation sequence. Conflicts fail closed.",
    " -- Check the matching archived execution. The caller deduplicates by executionId."
)
body = body.replace(
    " RETURN result||jsonb_build_object('recentConfirmed',jsonb_build_array(jsonb_build_object(",
    """ IF purchase.execution_id=ANY(execution_ids) OR cardinality(execution_ids)>=50
 THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
 execution_ids:=array_append(execution_ids,purchase.execution_id);
 recent_rows:=recent_rows||jsonb_build_array(jsonb_build_object("""
).replace("'unit','virtual_USD')));", "'unit','virtual_USD'));")

print((root / 'install-head.sql').read_text() + declare + (root / 'read-guard.sql').read_text()
      + body + '\n' + (root / 'series-finish.sql').read_text()
      + 'END $read$;\n' + (root / 'install-tail.sql').read_text(), end='')
