-- Retire only the verified empty 2026-12-08 window on the dedicated V5 copy.
-- Run as postgres before enabling any temporary roles. Native arm is separate.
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

CREATE TABLE IF NOT EXISTS polygon_prefix_replay.dedicated_empty_window_receipts (
 cluster_id text PRIMARY KEY CHECK(cluster_id='7716872950267547674'),
 armed_at timestamptz NOT NULL,
 until_at timestamptz NOT NULL,
 retired_at timestamptz NOT NULL CHECK(retired_at>=until_at),
 financial_sha256 text NOT NULL CHECK(financial_sha256 ~ '^[0-9a-f]{64}$'),
 old_window jsonb NOT NULL,
 epoch_checkpoint jsonb NOT NULL,
 archive_checkpoint jsonb NOT NULL
);
REVOKE ALL ON TABLE polygon_prefix_replay.dedicated_empty_window_receipts FROM PUBLIC;

DO $retire$
DECLARE w polygon_prefix_replay.dedicated_signal_window;
        cfg polygon_prefix_replay.fresh_epoch_installation;
        e polygon_prefix_replay.fresh_source_epochs;
        fresh demo_delivery.fresh_polygon_cursors;
        archive demo_delivery.fresh_polygon_cursors;
        digest text; trigger_mode "char"; window_source text;
        system_id constant text:='7716872950267547674';
        finance_before constant text:='c59ea5ce898718bfc576f05f2f0278cf3708567c6acba5aff3e1b438eadd7386';
        verified_at constant timestamptz:='2026-12-08T13:01:06.743537+00:00';
        rank_join constant text:=' CROSS JOIN LATERAL (';
        rank_time constant text:='AND (ev.item#>>''{payload,header,timestampSeconds}'')::bigint*1000>=c.start_ms';
BEGIN
 PERFORM pg_advisory_xact_lock(17851130,1);
 LOCK TABLE polygon_prefix_replay.dedicated_signal_window IN ACCESS EXCLUSIVE MODE;
 LOCK TABLE polygon_prefix_replay.dedicated_signal_pin IN SHARE MODE;
 IF EXISTS(SELECT FROM polygon_prefix_replay.dedicated_empty_window_receipts WHERE cluster_id=system_id)
 THEN RAISE EXCEPTION 'The verified empty window already has a retirement receipt' USING ERRCODE='55000'; END IF;
 IF EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
 OR EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database() AND usename<>'postgres')
 THEN RAISE EXCEPTION 'Close all temporary logins and connections first' USING ERRCODE='55000'; END IF;

 SELECT * INTO STRICT w FROM polygon_prefix_replay.dedicated_signal_window WHERE singleton AND cluster_id=system_id;
 SELECT * INTO STRICT cfg FROM polygon_prefix_replay.fresh_epoch_installation WHERE singleton AND cluster_id=system_id;
 SELECT * INTO STRICT e FROM polygon_prefix_replay.fresh_source_epochs WHERE singleton;
 SELECT * INTO STRICT fresh FROM demo_delivery.fresh_polygon_cursors
 WHERE (wallet,run_id,start_block,start_hash)=(e.wallet,e.source_run,e.anchor_height,e.anchor_hash) FOR SHARE;
 SELECT * INTO STRICT archive FROM demo_delivery.fresh_polygon_cursors
 WHERE (wallet,run_id)=(e.wallet,e.release_run) FOR SHARE;
 IF clock_timestamp()<w.until_at OR w.armed_at>verified_at OR e.registered_at>w.armed_at
 OR (e.anchor_height,fresh.height,archive.height,e.original_height) IS DISTINCT FROM
    (98685752::bigint,98686191::bigint,98370046::bigint,98305617::bigint)
 OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_pin)
 OR EXISTS(SELECT FROM polygon_prefix_replay.fresh_epoch_signals WHERE epoch_id=e.id)
 OR EXISTS(SELECT FROM demo_delivery.signals s WHERE (s.venue,s.trader_key)=('polymarket',e.wallet)
     AND s.occurred_at>=w.armed_at)
 OR EXISTS(SELECT FROM demo_delivery.jobs j WHERE j.finished_at IS NULL AND (j.lease_token IS NOT NULL OR j.lease_until IS NOT NULL))
 OR EXISTS(SELECT FROM live_buy_core.intents i WHERE i.admitted_at>=w.armed_at)
 OR EXISTS(SELECT FROM live_buy_core.executions x WHERE x.settled_at>=w.armed_at)
 OR NOT EXISTS(SELECT FROM demo_delivery.fresh_polygon_blocks b
     WHERE (b.wallet,b.run_id,b.height,b.block_hash)=(e.wallet,e.release_run,e.original_height,e.original_hash))
 OR NOT EXISTS(SELECT FROM demo_delivery.fresh_polygon_blocks b
     WHERE (b.wallet,b.run_id,b.height,b.block_hash)=(e.wallet,e.release_run,archive.height,archive.block_hash))
 THEN RAISE EXCEPTION 'Prior window no longer matches the verified empty run' USING ERRCODE='55000'; END IF;

 IF (SELECT array_agg(id ORDER BY id) FROM polygon.paper_sessions) IS DISTINCT FROM
      ARRAY['2d3c94e5-31f0-42fb-a93e-0b822f602cc1'::uuid,'a43fb6ea-3855-4dc2-a43e-dfabad9887f1'::uuid]
 OR (SELECT count(DISTINCT user_id) FROM polygon.paper_sessions)<>2
 THEN RAISE EXCEPTION 'Wrong dedicated pair' USING ERRCODE='55000'; END IF;
 SELECT encode(sha256(convert_to(jsonb_agg(live_buy_core.read_state(id) ORDER BY id)::text,'UTF8')),'hex')
 INTO digest FROM polygon.paper_sessions;
 IF digest IS DISTINCT FROM finance_before
 THEN RAISE EXCEPTION 'Dedicated account finance changed' USING ERRCODE='55000'; END IF;

 IF NOT (WITH chain AS (
   SELECT b.height,b.block_hash,b.parent_hash,b.events,h.header,
          lag(b.height) OVER (ORDER BY b.height) previous_height,
          lag(b.block_hash) OVER (ORDER BY b.height) previous_hash
   FROM demo_delivery.fresh_polygon_blocks b
   LEFT JOIN polygon_prefix_replay.fresh_epoch_headers h ON (h.epoch_id,h.wallet,h.source_run,h.height)=(e.id,b.wallet,b.run_id,b.height)
   WHERE (b.wallet,b.run_id)=(e.wallet,e.source_run)
 ) SELECT count(*)=fresh.height-e.anchor_height
   AND bool_and(height=coalesce(previous_height,e.anchor_height)+1
     AND parent_hash=coalesce(previous_hash,e.anchor_hash) AND events='[]'::jsonb
     AND header IS NOT NULL AND header->>'hash'=block_hash AND header->>'number'=height::text
     AND header->>'parentHash'=parent_hash) IS TRUE
   AND max(block_hash) FILTER(WHERE height=fresh.height)=fresh.block_hash FROM chain)
 THEN RAISE EXCEPTION 'Independent cursor is not an empty contiguous prefix' USING ERRCODE='55000'; END IF;

 SELECT t.tgenabled INTO STRICT trigger_mode FROM pg_trigger t
 WHERE t.tgrelid='polygon_prefix_replay.dedicated_signal_window'::regclass
   AND t.tgname='dedicated_keep_window' AND NOT t.tgisinternal
   AND t.tgfoid='polygon_prefix_replay.dedicated_keep_signal()'::regprocedure;
 IF trigger_mode NOT IN ('O','A') THEN
  RAISE EXCEPTION 'The original evidence guard is not active' USING ERRCODE='55000'; END IF;

 SELECT pg_get_functiondef(p.oid) INTO STRICT window_source FROM pg_proc p
 WHERE p.oid='polygon_prefix_replay.fresh_epoch_window_admits(uuid,bigint)'::regprocedure
   AND p.prosecdef AND p.provolatile='s' AND p.proargnames=ARRAY['sid','sig']
   AND p.proconfig=ARRAY['search_path=pg_catalog'];
 IF cardinality(string_to_array(window_source,rank_join))<>2
    OR cardinality(string_to_array(window_source,rank_time))<>2
 THEN RAISE EXCEPTION 'Unexpected independent Polygon admission gate' USING ERRCODE='55000'; END IF;
 -- Preserve the series and every canonical BUY. Only the within-window
 -- first-ten allowance starts again, so catch-up between windows uses no slots.
 EXECUTE replace(replace(window_source,rank_join,
   ' JOIN polygon_prefix_replay.dedicated_signal_window trial ON trial.singleton'||rank_join),rank_time,
   rank_time||' AND to_timestamp((ev.item#>>''{payload,header,timestampSeconds}'')::bigint)>=trial.armed_at');

 CREATE TRIGGER dedicated_keep_empty_receipts BEFORE UPDATE OR DELETE OR TRUNCATE
 ON polygon_prefix_replay.dedicated_empty_window_receipts FOR EACH STATEMENT
 EXECUTE FUNCTION polygon_prefix_replay.dedicated_keep_signal();
 ALTER TABLE polygon_prefix_replay.dedicated_empty_window_receipts ENABLE ALWAYS TRIGGER dedicated_keep_empty_receipts;
 INSERT INTO polygon_prefix_replay.dedicated_empty_window_receipts
 VALUES(system_id,w.armed_at,w.until_at,clock_timestamp(),digest,to_jsonb(w),to_jsonb(fresh),to_jsonb(archive));

 -- The old row is now immutable in the receipt. Disable only this trigger
 -- under the existing exclusive lock, and restore it before committing.
 ALTER TABLE polygon_prefix_replay.dedicated_signal_window DISABLE TRIGGER dedicated_keep_window;
 DELETE FROM polygon_prefix_replay.dedicated_signal_window WHERE singleton AND cluster_id=system_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'Empty window disappeared' USING ERRCODE='40001'; END IF;
 IF trigger_mode='A' THEN
  ALTER TABLE polygon_prefix_replay.dedicated_signal_window ENABLE ALWAYS TRIGGER dedicated_keep_window;
 ELSE
  ALTER TABLE polygon_prefix_replay.dedicated_signal_window ENABLE TRIGGER dedicated_keep_window;
 END IF;
END $retire$;
SELECT armed_at,until_at,retired_at,financial_sha256,
       epoch_checkpoint->>'height' AS resume_height,epoch_checkpoint->>'block_hash' AS resume_hash,
       archive_checkpoint->>'height' AS archive_height
FROM polygon_prefix_replay.dedicated_empty_window_receipts;
COMMIT;
