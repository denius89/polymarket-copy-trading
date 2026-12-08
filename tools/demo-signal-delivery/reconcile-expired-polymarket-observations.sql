-- Operator reconciliation of already observed, expired Polygon purchases.
-- Does not acquire a purchase lease or change the financial or source snapshots.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path = pg_catalog;
SET LOCAL lock_timeout = '3s';
SET LOCAL statement_timeout = '20s';
SELECT set_config('cct_observed.db', :'target_db', true) AS archive_db,
       set_config('cct_observed.system', :'target_system_id', true) AS archive_system,
       set_config('cct_observed.session', :'target_session'::uuid::text, true) AS archive_session,
       set_config('cct_observed.signals', :'expected_signals'::bigint[]::text, true) AS archive_signals,
       set_config('cct_observed.apply', :'apply'::boolean::text, true) AS archive_apply \gset

DO $reconcile$
DECLARE
  sid constant uuid := current_setting('cct_observed.session')::uuid;
  expected constant bigint[] := current_setting('cct_observed.signals')::bigint[];
  apply constant boolean := current_setting('cct_observed.apply')::boolean;
  stamp constant timestamptz := statement_timestamp();
  paper polygon.paper_sessions;
  stream polygon_live_activity.stream;
  finance jsonb;
  candidates jsonb;
  matched bigint[];
  touched bigint;
BEGIN
  IF session_user <> 'postgres' OR current_user <> 'postgres'
     OR current_database() <> current_setting('cct_observed.db')
     OR (SELECT system_identifier::text FROM pg_control_system()) <> current_setting('cct_observed.system')
     OR cardinality(expected) NOT BETWEEN 1 AND 32
  THEN RAISE EXCEPTION 'Unexpected reconciliation scope'; END IF;

  SELECT * INTO STRICT paper FROM polygon.paper_sessions WHERE id=sid FOR UPDATE;
  SELECT * INTO STRICT stream FROM polygon_live_activity.stream WHERE session_id=sid FOR UPDATE;
  finance := live_buy_core.read_state(sid);
  IF paper.lifecycle <> 'active' OR paper.evaluation_deadline_at IS NULL
     OR paper.evaluation_deadline_at > stamp OR finance IS NULL
     OR NOT EXISTS (SELECT FROM polygon.user_session_slots u
         WHERE (u.id,u.user_id,u.current_session_id)=(paper.slot_id,paper.user_id,sid))
  THEN RAISE EXCEPTION 'Expected the expired current demo with its financial snapshot'; END IF;

  WITH scoped AS MATERIALIZED (
    SELECT j.signal_id, o.id AS observation_id, o.header,
           d.checks->'evidence' AS evidence, s.execution_key, s.payload, source.wallet, source.run_id
    FROM demo_delivery.jobs j
    JOIN demo_delivery.signals s ON s.id=j.signal_id
    JOIN demo_delivery.closed_polygon_source source
      ON source.session_id=j.session_id AND source.wallet=s.trader_key
    JOIN polygon_live_activity.observations o
      ON o.session_id=j.session_id AND o.transaction_hash=s.payload#>>'{log,transactionHash}'
         AND o.log_index=CASE WHEN s.payload#>>'{log,logIndex}' ~ '^(0|[1-9][0-9]{0,77})$'
                             THEN (s.payload#>>'{log,logIndex}')::numeric END
         AND o.raw_log=s.payload->'log' AND o.header=s.payload->'header'
    JOIN polygon_live_activity.decisions d ON (d.session_id,d.observation_id)=(o.session_id,o.id)
    WHERE j.session_id=sid AND j.signal_id=ANY(expected) AND j.finished_at IS NULL
      AND (j.lease_until IS NULL OR j.lease_until<=stamp)
      AND s.expires_at<=stamp AND s.expires_at=s.occurred_at+interval '30 seconds'
      AND o.classification='accepted' AND d.status='pending'
      AND d.checks->>'executionAdmission'='awaiting_quote'
      AND d.checks#>>'{evidence,signalId}'=j.signal_id::text
      AND NOT EXISTS (SELECT FROM live_buy_core.intents i
          WHERE (i.session_id,i.observation_id)=(sid,o.id))
      AND NOT EXISTS (SELECT FROM polygon_buy.admissions a
          WHERE (a.session_id,a.transaction_hash,a.log_index)=(sid,o.transaction_hash,o.log_index)
            AND (a.kind<>'reserve' OR a.expires_at>stamp OR EXISTS (
                SELECT FROM polygon_buy.commands c WHERE (c.session_id,c.admission_id)=(sid,a.id))))
      AND NOT EXISTS (SELECT FROM demo_delivery.archived_polygon_jobs a
          WHERE (a.session_id,a.signal_id)=(sid,j.signal_id))
      AND NOT EXISTS (SELECT FROM demo_delivery.polygon_waiting_outcomes w
          WHERE w.observation_id=o.id OR (w.session_id,w.signal_id)=(sid,j.signal_id))
    ORDER BY j.signal_id FOR UPDATE OF j
  ), eligible AS (
    SELECT x.signal_id, x.observation_id FROM scoped x
    JOIN polygon_live_activity.observations o ON o.id=x.observation_id
    JOIN polygon_live_activity.decisions d ON d.observation_id=o.id AND d.session_id=o.session_id
    WHERE demo_delivery.polygon_waiting_valid(x.observation_id,x.evidence,false) IS TRUE
      AND EXISTS (SELECT FROM demo_delivery.fresh_polygon_blocks b
          CROSS JOIN LATERAL jsonb_array_elements(b.events) event
          WHERE (b.wallet,b.run_id)=(x.wallet,x.run_id)
            AND b.height=CASE WHEN x.header->>'number' ~ '^[1-9][0-9]{0,14}$'
                              THEN (x.header->>'number')::bigint END
            AND b.block_hash=x.header->>'hash' AND b.parent_hash=x.header->>'parentHash'
            AND event->>'executionKey'=x.execution_key AND event->'payload'=x.payload)
      AND polygon_buy.item(o,d)#>>'{decision,status}'='skipped'
  )
  SELECT array_agg(signal_id ORDER BY signal_id),jsonb_agg(to_jsonb(eligible) ORDER BY signal_id)
    INTO matched,candidates FROM eligible;

  IF matched IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'Observed expiry proof covers % of % expected signals',
      coalesce(cardinality(matched),0),cardinality(expected);
  END IF;
  IF NOT apply THEN
    RAISE NOTICE 'Verified % observed expired jobs; no changes', cardinality(matched);
    RETURN;
  END IF;

  INSERT INTO demo_delivery.polygon_waiting_outcomes
    (session_id,signal_id,observation_id,reason,completed_at)
  SELECT sid,e.signal_id,e.observation_id,'signal_expired',stamp
  FROM jsonb_to_recordset(candidates) e(signal_id bigint, observation_id uuid);

  UPDATE demo_delivery.jobs j
     SET finished_at=stamp,finish_reason='acknowledged',lease_token=NULL,lease_until=NULL
   WHERE j.session_id=sid AND j.signal_id=ANY(matched) AND j.finished_at IS NULL;
  GET DIAGNOSTICS touched=ROW_COUNT;
  IF touched<>cardinality(matched) OR live_buy_core.read_state(sid) IS DISTINCT FROM finance
     OR NOT EXISTS (SELECT FROM polygon.paper_sessions p WHERE p.id=sid AND to_jsonb(p)=to_jsonb(paper))
     OR NOT EXISTS (SELECT FROM polygon_live_activity.stream s WHERE s.session_id=sid AND to_jsonb(s)=to_jsonb(stream))
  THEN RAISE EXCEPTION 'Observed receipts or session evidence changed'; END IF;
  RAISE NOTICE 'Reconciled % expired observations; financial and source state preserved', touched;
END
$reconcile$;
COMMIT;
