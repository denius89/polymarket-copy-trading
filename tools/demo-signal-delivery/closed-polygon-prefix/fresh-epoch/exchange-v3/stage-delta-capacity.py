"""Stage the portfolio load bench with the same snapshot delta as closed Oracle."""
from pathlib import Path
import shutil
import sys


FILES = (
    "polygon-retained-portfolio-load.mjs",
    "polymarket-taker-replay.json",
    "polygon-portfolio-cached-state.sql",
    "polygon-portfolio-graph-flush.sql",
    "polygon-portfolio-graph-tail-research.sql",
    "polygon-portfolio-atomic-purchase.sql",
    "polygon-portfolio-graph-tail-seal.sql",
)


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise ValueError(f"Unexpected portfolio fixture definition: {old}")
    return text.replace(old, new, 1)


def main():
    source, target, *options = sys.argv[1:]
    if options not in ([], ["--native-rational"]):
        raise ValueError("Expected only the optional --native-rational switch")
    repo, destination = (Path(arg).resolve() for arg in (source, target))
    fixture = destination / "tools/demo-signal-delivery"
    fixture.mkdir(parents=True, exist_ok=False)
    (destination / "node_modules").symlink_to(repo / "node_modules", target_is_directory=True)
    (destination / "tools/staff-q06-local").symlink_to(repo / "tools/staff-q06-local", target_is_directory=True)
    for name in FILES:
        shutil.copyfile(repo / "tools/demo-signal-delivery" / name, fixture / name)
    if options:
        name = "polygon-portfolio-native-rational.sql"
        shutil.copyfile(repo / "tools/demo-signal-delivery" / name, fixture / name)
        runner = fixture / "polygon-retained-portfolio-load.mjs"
        runner.write_text(replace_once(runner.read_text(),
            "const nativeRational = ['rational','bound'].includes(statePlan);",
            "const nativeRational = ['rational','bound','atomic'].includes(statePlan);"))

    oracle = Path(__file__).with_name("receipt-snapshot-delta.sql").read_text()
    delta_start = "CREATE FUNCTION live_buy_core.closed_snapshot_delta("
    wrapper_start = "CREATE FUNCTION live_buy_core.closed_snapshot_from_seal("
    delta = oracle[oracle.index(delta_start):oracle.index(wrapper_start)]
    wrapper = """CREATE FUNCTION live_buy_core.closed_snapshot_from_seal(sid uuid,v bigint,sn uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $delta$
 SELECT live_buy_core.closed_snapshot_delta(x.sid,x.intent,$2,$3,s.data,i.quota_day)
 FROM live_buy_core.portfolio_tail_attempt x
 JOIN live_buy_core.snapshots s ON (s.session_id,s.version)=(x.sid,x.version)
 JOIN live_buy_core.intents i ON (i.session_id,i.id)=(x.sid,x.intent)
 JOIN live_buy_core.scopes scope ON scope.session_id=x.sid
 WHERE (x.tx,x.sid)=(pg_current_xact_id_if_assigned(),$1) AND $2 IN(x.version+1,x.version+2)
   AND i.quota_day=(live_buy_core.event_time(x.sid,x.version) AT TIME ZONE scope.timezone_name)::date
$delta$;
"""
    compile_state = oracle[oracle.index("DO $compile$"):oracle.index(" f:='live_buy_core.closed_book_begin")]
    compile_state = replace_once(compile_state, "live_buy_core.closed_book_history_attempt x",
                                 "live_buy_core.portfolio_tail_attempt x")
    compile_state = replace_once(compile_state, "x.intent_id)", "x.intent)")
    seal = fixture / "polygon-portfolio-graph-tail-seal.sql"
    event_trigger = "CREATE EVENT TRIGGER portfolio_tail_contract_ddl"
    seal.write_text(replace_once(seal.read_text(), event_trigger,
                                 delta + wrapper + compile_state + "END $compile$;\n" + event_trigger))


if __name__ == "__main__":
    main()
