-- Retain the completed window and allow the next signal of a closed demo series.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='55s';
SELECT set_config('polygon_prefix_replay.series_expected_signal',:'signal_id'::bigint::text,true) AS expected \gset

DO $retire$
DECLARE w polygon_prefix_replay.dedicated_signal_window;
        p polygon_prefix_replay.dedicated_signal_pin;
        e polygon_prefix_replay.fresh_source_epochs;
        live demo_delivery.fresh_polygon_cursors;
        archive demo_delivery.fresh_polygon_cursors;
        r record; g record; mode "char"; affected integer;
BEGIN
 LOCK TABLE polygon_prefix_replay.dedicated_signal_window IN ACCESS EXCLUSIVE MODE;
 LOCK TABLE polygon_prefix_replay.dedicated_signal_pin IN ACCESS EXCLUSIVE MODE;
 SELECT * INTO STRICT w FROM polygon_prefix_replay.dedicated_signal_window WHERE singleton;
 SELECT * INTO STRICT p FROM polygon_prefix_replay.dedicated_signal_pin WHERE singleton;
 SELECT * INTO STRICT e FROM polygon_prefix_replay.fresh_source_epochs WHERE singleton;
 SELECT * INTO STRICT live FROM demo_delivery.fresh_polygon_cursors WHERE (wallet,run_id)=(e.wallet,e.source_run) FOR SHARE;
 SELECT * INTO STRICT archive FROM demo_delivery.fresh_polygon_cursors WHERE (wallet,run_id)=(e.wallet,e.release_run) FOR SHARE;
 IF session_user<>'postgres'
 OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
 OR w.cluster_id<>'7716872950267547674' OR clock_timestamp()<p.expires_at
 OR p.signal_id<>current_setting('polygon_prefix_replay.series_expected_signal')::bigint
 OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
 OR EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database() AND usename<>'postgres')
 OR (SELECT count(*) FROM demo_delivery.jobs WHERE signal_id=p.signal_id)<>2
 OR EXISTS(SELECT FROM live_buy_core.intents WHERE pair_live_signal_id=p.signal_id
           GROUP BY session_id HAVING count(*)>1)
 OR EXISTS(SELECT FROM polygon_buy.verified_quotes WHERE quote#>>'{estimate,evidence,sourceProof,signalId}'=p.signal_id::text
           GROUP BY session_id HAVING count(*)>1)
 OR NOT EXISTS(SELECT FROM polygon_prefix_replay.fresh_epoch_signals es
     WHERE (es.epoch_id,es.signal_id,es.execution_key,es.source_payload)=(e.id,p.signal_id,p.execution_key,p.source_payload))
 THEN RAISE EXCEPTION 'Unexpected or unexpired ExchangeV3 pin'; END IF;
 FOR r IN
  SELECT j.session_id,j.finished_at,j.finish_reason,j.lease_until,q.quote,
     i.id AS intent_id,x.id AS execution_id,i.condition_id,i.token_id,
     (SELECT count(*) FROM live_buy_core.journal_entries l
      WHERE (l.session_id,l.intent_id,l.asset,l.account)=(i.session_id,i.id,'virtual_USD','paper_cash')) AS debits,
     EXISTS(SELECT FROM live_buy_core.outbox o WHERE (o.session_id,o.command_id)=(x.session_id,x.command_id)
               AND o.payload->>'kind'='settle') AS activity,
     EXISTS(SELECT FROM live_buy_core.positions h WHERE (h.session_id,h.condition_id,h.token_id)=(i.session_id,i.condition_id,i.token_id)
               AND live_buy_core.positive(h.quantity)) AS position
  FROM demo_delivery.jobs j
  LEFT JOIN polygon_buy.verified_quotes q ON q.session_id=j.session_id AND
        q.quote#>>'{estimate,evidence,sourceProof,signalId}'=p.signal_id::text
  LEFT JOIN live_buy_core.intents i ON (i.session_id,i.pair_live_signal_id)=(j.session_id,p.signal_id)
  LEFT JOIN live_buy_core.executions x ON (x.session_id,x.intent_id)=(i.session_id,i.id)
  WHERE j.signal_id=p.signal_id
 LOOP
  IF r.session_id NOT IN ('2d3c94e5-31f0-42fb-a93e-0b822f602cc1'::uuid,'a43fb6ea-3855-4dc2-a43e-dfabad9887f1'::uuid)
  OR r.lease_until>clock_timestamp()
  OR (r.intent_id IS NULL)<>(r.execution_id IS NULL)
  OR (r.execution_id IS NOT NULL AND (
   r.quote IS NULL OR r.debits<>1 OR NOT r.activity OR NOT r.position
   OR r.finish_reason IS DISTINCT FROM 'acknowledged'))
  OR (r.execution_id IS NULL AND (r.debits<>0 OR r.activity))
  THEN RAISE EXCEPTION 'Unresolved or inconsistent financial result for signal %',p.signal_id;
  END IF;
 END LOOP;
 INSERT INTO polygon_prefix_replay.dedicated_closed_pin_receipts VALUES
  (p.signal_id,w.cluster_id,clock_timestamp(),to_jsonb(w),to_jsonb(p),to_jsonb(live),to_jsonb(archive));
 FOR g IN SELECT * FROM (VALUES
   ('dedicated_signal_pin'::text,'dedicated_keep_pin'::text),
   ('dedicated_signal_window'::text,'dedicated_keep_window'::text)
 ) names(tab,trg)
 LOOP
  SELECT t.tgenabled INTO STRICT mode FROM pg_trigger t
  WHERE t.tgrelid=to_regclass('polygon_prefix_replay.'||g.tab)
   AND t.tgname=g.trg AND t.tgfoid='polygon_prefix_replay.dedicated_keep_signal()'::regprocedure;
  IF mode NOT IN ('O','A') THEN RAISE EXCEPTION 'Original pin or window guard changed'; END IF;
  EXECUTE format('ALTER TABLE polygon_prefix_replay.%I DISABLE TRIGGER %I',g.tab,g.trg);
  EXECUTE format('DELETE FROM polygon_prefix_replay.%I WHERE singleton',g.tab);
  GET DIAGNOSTICS affected=ROW_COUNT;
  IF affected<>1 THEN RAISE EXCEPTION 'Window changed during retirement'; END IF;
  EXECUTE format('ALTER TABLE polygon_prefix_replay.%I ENABLE%s TRIGGER %I',
     g.tab,case when mode='A' then ' ALWAYS' else '' end,g.trg);
 END LOOP;
 PERFORM polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
 FOR r IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
  IF polygon_prefix_replay.refresh(r.sid) IS DISTINCT FROM true
    OR live_buy_core.valid(r.sid) IS DISTINCT FROM true OR polygon_buy.command_valid(r.sid) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'Retired signal history did not revalidate'; END IF;
 END LOOP;
END $retire$;

SELECT signal_id,retired_at,source_checkpoint->>'height',archive_checkpoint->>'height'
FROM polygon_prefix_replay.dedicated_closed_pin_receipts WHERE signal_id=:'signal_id'::bigint;
\if :apply
COMMIT;
\else
ROLLBACK;
\endif
