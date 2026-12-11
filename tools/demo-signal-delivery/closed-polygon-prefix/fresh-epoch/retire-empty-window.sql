-- Repeatable retirement of an expired window with no fresh signals or money effects.
-- Required psql vars: armed_at, finance_sha256, apply. Arm the next window separately.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='30s';
SELECT set_config('polygon_prefix_replay.retiring_empty_start',:'armed_at'::timestamptz::text,true) AS start_pin,
       set_config('polygon_prefix_replay.retiring_empty_finance',:'finance_sha256',true) AS finance_pin \gset
DO $$ BEGIN
 IF session_user<>'postgres' OR current_user<>'postgres'
 OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'Wrong sealed Oracle target' USING ERRCODE='42501'; END IF;
END $$;

CREATE TABLE IF NOT EXISTS polygon_prefix_replay.dedicated_idle_window_receipts (
 cluster_id text NOT NULL CHECK(cluster_id='7716872950267547674'),
 armed_at timestamptz NOT NULL,
 until_at timestamptz NOT NULL,
 retired_at timestamptz NOT NULL CHECK(retired_at>=until_at),
 financial_sha256 text NOT NULL CHECK(financial_sha256~'^[0-9a-f]{64}$'),
 window_evidence jsonb NOT NULL,
 source_checkpoint jsonb NOT NULL,
 archive_checkpoint jsonb NOT NULL,
 PRIMARY KEY(cluster_id,armed_at)
);
REVOKE ALL ON TABLE polygon_prefix_replay.dedicated_idle_window_receipts FROM PUBLIC,polygon_executor;
DO $$ BEGIN
 IF NOT EXISTS(SELECT FROM pg_trigger t WHERE t.tgrelid='polygon_prefix_replay.dedicated_idle_window_receipts'::regclass
       AND t.tgname='immutable_idle_window_receipts') THEN
  CREATE TRIGGER immutable_idle_window_receipts BEFORE UPDATE OR DELETE OR TRUNCATE
    ON polygon_prefix_replay.dedicated_idle_window_receipts FOR EACH STATEMENT
    EXECUTE FUNCTION polygon_prefix_replay.dedicated_keep_signal();
  ALTER TABLE polygon_prefix_replay.dedicated_idle_window_receipts ENABLE ALWAYS TRIGGER immutable_idle_window_receipts;
 END IF;
 IF NOT EXISTS(SELECT FROM pg_trigger t WHERE t.tgrelid='polygon_prefix_replay.dedicated_idle_window_receipts'::regclass
       AND t.tgname='immutable_idle_window_receipts' AND t.tgenabled='A'
       AND t.tgfoid='polygon_prefix_replay.dedicated_keep_signal()'::regprocedure)
 THEN RAISE EXCEPTION 'The idle window evidence must be immutable'; END IF;
END $$;

DO $retire$
DECLARE w polygon_prefix_replay.dedicated_signal_window;
        e polygon_prefix_replay.fresh_source_epochs;
        fresh demo_delivery.fresh_polygon_cursors;
        archive demo_delivery.fresh_polygon_cursors;
        mode "char"; digest text;
BEGIN
 LOCK TABLE polygon_prefix_replay.dedicated_signal_window IN ACCESS EXCLUSIVE MODE;
 LOCK TABLE polygon_prefix_replay.dedicated_signal_pin IN SHARE MODE;
 SELECT * INTO STRICT w FROM polygon_prefix_replay.dedicated_signal_window WHERE singleton;
 SELECT * INTO STRICT e FROM polygon_prefix_replay.fresh_source_epochs WHERE singleton;
 SELECT * INTO STRICT fresh FROM demo_delivery.fresh_polygon_cursors
  WHERE (wallet,run_id)=(e.wallet,e.source_run) FOR SHARE;
 SELECT * INTO STRICT archive FROM demo_delivery.fresh_polygon_cursors
  WHERE (wallet,run_id)=(e.wallet,e.release_run) FOR SHARE;
 SELECT encode(sha256(convert_to(jsonb_agg(live_buy_core.read_state(id) ORDER BY id)::text,'UTF8')),'hex')
 INTO digest FROM polygon.paper_sessions;
 IF w.cluster_id<>'7716872950267547674' OR clock_timestamp()<w.until_at
 OR w.armed_at IS DISTINCT FROM current_setting('polygon_prefix_replay.retiring_empty_start')::timestamptz
 OR digest IS DISTINCT FROM current_setting('polygon_prefix_replay.retiring_empty_finance')
 OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname NOT IN ('postgres','polygon_pair_activity_reader'))
 OR EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database() AND usename NOT IN ('postgres','polygon_pair_activity_reader'))
 OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_pin)
 OR EXISTS(SELECT FROM polygon_prefix_replay.fresh_epoch_signals es JOIN demo_delivery.signals s ON s.id=es.signal_id
           WHERE es.epoch_id=e.id AND s.occurred_at>=w.armed_at)
 OR EXISTS(SELECT FROM live_buy_core.intents i WHERE i.admitted_at>=w.armed_at)
 OR EXISTS(SELECT FROM live_buy_core.executions x WHERE x.settled_at>=w.armed_at)
 OR EXISTS(SELECT FROM demo_delivery.jobs j WHERE j.finished_at IS NULL AND j.lease_until>clock_timestamp())
 THEN RAISE EXCEPTION 'Expected the expired idle window and its original finances'; END IF;
 INSERT INTO polygon_prefix_replay.dedicated_idle_window_receipts VALUES
  (w.cluster_id,w.armed_at,w.until_at,clock_timestamp(),digest,to_jsonb(w),to_jsonb(fresh),to_jsonb(archive));
 SELECT t.tgenabled INTO STRICT mode FROM pg_trigger t
 WHERE t.tgrelid='polygon_prefix_replay.dedicated_signal_window'::regclass AND t.tgname='dedicated_keep_window'
   AND t.tgfoid='polygon_prefix_replay.dedicated_keep_signal()'::regprocedure;
 IF mode NOT IN ('O','A') THEN RAISE EXCEPTION 'The window evidence guard changed'; END IF;
 ALTER TABLE polygon_prefix_replay.dedicated_signal_window DISABLE TRIGGER dedicated_keep_window;
 DELETE FROM polygon_prefix_replay.dedicated_signal_window WHERE singleton AND armed_at=w.armed_at;
 IF NOT FOUND THEN RAISE EXCEPTION 'Idle window disappeared'; END IF;
 IF mode='A' THEN
   ALTER TABLE polygon_prefix_replay.dedicated_signal_window ENABLE ALWAYS TRIGGER dedicated_keep_window;
 ELSE
   ALTER TABLE polygon_prefix_replay.dedicated_signal_window ENABLE TRIGGER dedicated_keep_window;
 END IF;
END $retire$;
SELECT armed_at,retired_at,source_checkpoint->>'height' fresh_height,archive_checkpoint->>'height' archive_height
FROM polygon_prefix_replay.dedicated_idle_window_receipts
WHERE armed_at=current_setting('polygon_prefix_replay.retiring_empty_start')::timestamptz;
\if :apply
COMMIT;
\else
ROLLBACK;
\endif
