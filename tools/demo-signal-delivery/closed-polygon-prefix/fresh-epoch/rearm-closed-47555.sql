-- Preserve the expired, terminally reconciled 47555 window before native arm.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='30s';
DO $$ BEGIN
 IF session_user<>'postgres' OR current_user<>'postgres'
 OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'Wrong sealed Oracle target' USING ERRCODE='42501'; END IF;
END $$;

CREATE TABLE polygon_prefix_replay.dedicated_closed_pin_receipts (
 signal_id bigint PRIMARY KEY REFERENCES demo_delivery.signals(id),
 cluster_id text NOT NULL CHECK(cluster_id='7716872950267547674'),
 retired_at timestamptz NOT NULL,
 window_evidence jsonb NOT NULL, pin_evidence jsonb NOT NULL,
 source_checkpoint jsonb NOT NULL, archive_checkpoint jsonb NOT NULL
);
REVOKE ALL ON TABLE polygon_prefix_replay.dedicated_closed_pin_receipts FROM PUBLIC,polygon_executor;
CREATE TRIGGER immutable_closed_pin_receipts BEFORE UPDATE OR DELETE OR TRUNCATE
 ON polygon_prefix_replay.dedicated_closed_pin_receipts FOR EACH STATEMENT
 EXECUTE FUNCTION polygon_prefix_replay.dedicated_keep_signal();
ALTER TABLE polygon_prefix_replay.dedicated_closed_pin_receipts ENABLE ALWAYS TRIGGER immutable_closed_pin_receipts;

DO $retire$
DECLARE window_row polygon_prefix_replay.dedicated_signal_window;
        pin polygon_prefix_replay.dedicated_signal_pin;
        e polygon_prefix_replay.fresh_source_epochs;
        src demo_delivery.fresh_polygon_cursors;
        archive demo_delivery.fresh_polygon_cursors;
        guard_row record; trigger_mode "char"; affected integer;
BEGIN
 LOCK TABLE polygon_prefix_replay.dedicated_signal_window IN ACCESS EXCLUSIVE MODE;
 LOCK TABLE polygon_prefix_replay.dedicated_signal_pin IN ACCESS EXCLUSIVE MODE;
 SELECT * INTO STRICT window_row FROM polygon_prefix_replay.dedicated_signal_window WHERE singleton;
 SELECT * INTO STRICT pin FROM polygon_prefix_replay.dedicated_signal_pin WHERE singleton;
 SELECT * INTO STRICT e FROM polygon_prefix_replay.fresh_source_epochs WHERE singleton;
 SELECT * INTO STRICT src FROM demo_delivery.fresh_polygon_cursors
 WHERE (wallet,run_id)=(e.wallet,e.source_run) FOR SHARE;
 SELECT * INTO STRICT archive FROM demo_delivery.fresh_polygon_cursors
 WHERE (wallet,run_id)=(e.wallet,e.release_run) FOR SHARE;
 IF pin.signal_id<>47555 OR statement_timestamp()<LEAST(window_row.until_at,pin.expires_at)
 OR window_row.cluster_id<>'7716872950267547674'
 OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
 OR EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database() AND usename<>'postgres')
 OR EXISTS(SELECT FROM live_buy_core.intents i WHERE i.pair_live_signal_id=47555)
 OR (SELECT count(*) FROM polygon_prefix_replay.closed_failed_buy_47555 r
    WHERE polygon_prefix_replay.failed_buy_47555_matches(r.session_id,r.signal_id,r.observation_id))<>2
 OR (SELECT encode(sha256(convert_to(jsonb_agg(live_buy_core.read_state(id) ORDER BY id)::text,'UTF8')),'hex')
     FROM polygon.paper_sessions) IS DISTINCT FROM 'c59ea5ce898718bfc576f05f2f0278cf3708567c6acba5aff3e1b438eadd7386'
 OR NOT EXISTS(SELECT FROM polygon_prefix_replay.fresh_epoch_signals es
    WHERE (es.epoch_id,es.signal_id,es.execution_key,es.source_payload)=(e.id,pin.signal_id,pin.execution_key,pin.source_payload))
 THEN RAISE EXCEPTION 'Expected the expired pin and both unchanged accounts with terminal evidence'; END IF;
 INSERT INTO polygon_prefix_replay.dedicated_closed_pin_receipts VALUES
  (pin.signal_id,window_row.cluster_id,clock_timestamp(),to_jsonb(window_row),to_jsonb(pin),to_jsonb(src),to_jsonb(archive));
 FOR guard_row IN SELECT * FROM (VALUES
   ('dedicated_signal_pin'::text,'dedicated_keep_pin'::text),
   ('dedicated_signal_window'::text,'dedicated_keep_window'::text)
 ) g(table_name,trigger_name)
 LOOP
   SELECT t.tgenabled INTO STRICT trigger_mode FROM pg_trigger t
   WHERE t.tgrelid=to_regclass('polygon_prefix_replay.'||guard_row.table_name)
     AND t.tgname=guard_row.trigger_name AND t.tgfoid='polygon_prefix_replay.dedicated_keep_signal()'::regprocedure;
   IF trigger_mode NOT IN ('O','A') THEN RAISE EXCEPTION 'Original pin or window guard changed'; END IF;
   EXECUTE format('ALTER TABLE polygon_prefix_replay.%I DISABLE TRIGGER %I',guard_row.table_name,guard_row.trigger_name);
   EXECUTE format('DELETE FROM polygon_prefix_replay.%I WHERE singleton',guard_row.table_name);
   GET DIAGNOSTICS affected=ROW_COUNT;
   IF affected<>1 THEN RAISE EXCEPTION 'Transient pin or window changed'; END IF;
   IF trigger_mode='A' THEN
     EXECUTE format('ALTER TABLE polygon_prefix_replay.%I ENABLE ALWAYS TRIGGER %I',guard_row.table_name,guard_row.trigger_name);
   ELSE
     EXECUTE format('ALTER TABLE polygon_prefix_replay.%I ENABLE TRIGGER %I',guard_row.table_name,guard_row.trigger_name);
   END IF;
 END LOOP;
END $retire$;

DO $display$
DECLARE body text:=pg_get_functiondef('polygon.recent_confirmed_buys_v1(jsonb)'::regprocedure);
 anchor constant text:=E' IF NOT FOUND THEN RETURN polygon.err(\'RECORD_UNAVAILABLE\'); END IF;\n\n SELECT * INTO source';
BEGIN
 IF cardinality(string_to_array(body,anchor))<>2 THEN RAISE EXCEPTION 'Unexpected confirmed buy read'; END IF;
 EXECUTE replace(body,anchor,E' IF NOT FOUND THEN\n'
   ||'   IF NOT EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_pin) THEN RETURN result; END IF;'
   ||E'\n   RETURN polygon.err(\'RECORD_UNAVAILABLE\');\n END IF;\n\n SELECT * INTO source');
END $display$;

SELECT signal_id,retired_at,source_checkpoint->>'height' fresh_height,archive_checkpoint->>'height' archive_height
FROM polygon_prefix_replay.dedicated_closed_pin_receipts;
\if :apply
COMMIT;
\else
ROLLBACK;
\endif
