-- Operator reconciliation of expired BUY delivery jobs. No personal Activity
-- outcomes are created here. Run first with apply=false on the pinned database.
-- Required psql variables: target_db, target_system_id, target_session,
-- expected_pending, expected_archived, apply (true or false).
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path = pg_catalog;
SET LOCAL lock_timeout = '3s';
SET LOCAL statement_timeout = '60s';
SELECT set_config('cct_archive.db', :'target_db', true) AS archive_db,
       set_config('cct_archive.system_id', :'target_system_id', true) AS archive_system,
       set_config('cct_archive.sid', :'target_session'::uuid::text, true) AS archive_session,
       set_config('cct_archive.expected_pending', :'expected_pending'::bigint::text, true) AS archive_pending,
       set_config('cct_archive.expected_archived', :'expected_archived'::bigint::text, true) AS archive_eligible,
       set_config('cct_archive.apply', :'apply'::boolean::text, true) AS archive_apply \gset

DO $archive$
DECLARE
  sid constant uuid := current_setting('cct_archive.sid')::uuid;
  expected_pending constant bigint := current_setting('cct_archive.expected_pending')::bigint;
  expected_archived constant bigint := current_setting('cct_archive.expected_archived')::bigint;
  apply constant boolean := current_setting('cct_archive.apply')::boolean;
  recorded_at constant timestamptz := clock_timestamp();
  paper polygon.paper_sessions;
  stream polygon_live_activity.stream;
  source_wallet text;
  source_run uuid;
  finance jsonb;
  pending bigint;
  eligible bigint;
  touched bigint;
BEGIN
  IF session_user <> 'postgres' OR current_user <> 'postgres'
     OR current_database() <> current_setting('cct_archive.db')
     OR (SELECT system_identifier::text FROM pg_control_system()) <> current_setting('cct_archive.system_id')
     OR expected_pending < 0 OR expected_archived < 0 OR expected_archived > expected_pending
  THEN RAISE EXCEPTION 'Unexpected database or job counts'; END IF;

  -- Follow personal writer lock order. Existing financial effects and personal
  -- history remain for their own reconciliation path.
  SELECT * INTO STRICT paper FROM polygon.paper_sessions WHERE id=sid FOR UPDATE;
  SELECT * INTO STRICT stream FROM polygon_live_activity.stream WHERE session_id=sid FOR UPDATE;
  SELECT a.owner_address,a.run_id INTO STRICT source_wallet,source_run
  FROM polygon_live_activity.assignments a
  JOIN demo_delivery.subscriptions sub ON sub.session_id=a.session_id AND sub.trader_key=a.owner_address
  WHERE a.session_id=sid AND sub.venue='polymarket';
  finance := live_buy_core.read_state(sid);
  IF paper.lifecycle <> 'active' OR paper.evaluation_deadline_at IS NULL OR paper.evaluation_deadline_at > recorded_at
     OR finance IS NULL
     OR NOT EXISTS (SELECT FROM polygon.user_session_slots u
         WHERE (u.id,u.user_id,u.current_session_id)=(paper.slot_id,paper.user_id,sid))
  THEN RAISE EXCEPTION 'Expected an expired Polymarket evaluation with a financial snapshot'; END IF;

  CREATE TEMP TABLE expiry_archive_candidates ON COMMIT DROP AS
  WITH jobs AS MATERIALIZED (
    SELECT j.signal_id,j.lease_until,s.venue,s.trader_key,s.occurred_at,s.expires_at,s.payload,s.execution_key
    FROM demo_delivery.jobs j JOIN demo_delivery.signals s ON s.id=j.signal_id
    WHERE j.session_id=sid AND j.finished_at IS NULL
    ORDER BY j.signal_id FOR UPDATE OF j
  ), decoded AS (
    SELECT jobs.*,
      CASE WHEN payload#>>'{header,number}' ~ '^[1-9][0-9]{0,14}$'
           THEN (payload#>>'{header,number}')::bigint END AS height,
      CASE WHEN payload#>>'{header,timestampSeconds}' ~ '^[1-9][0-9]{0,9}$'
           THEN to_timestamp((payload#>>'{header,timestampSeconds}')::bigint) END AS block_time,
      CASE WHEN payload#>>'{log,logIndex}' ~ '^(0|[1-9][0-9]{0,77})$'
           THEN (payload#>>'{log,logIndex}')::numeric END AS log_index,
      payload#>>'{log,transactionHash}' AS tx_hash
    FROM jobs
  )
  SELECT j.signal_id,
    CASE
      WHEN j.venue<>'polymarket' OR j.trader_key<>source_wallet
        OR j.payload->>'kind' IS DISTINCT FROM 'polygon-finalized-buy'
        OR j.payload#>>'{log,side}' IS DISTINCT FROM 'BUY'
        OR j.payload#>>'{log,owner}' IS DISTINCT FROM source_wallet
        OR j.payload#>'{log,blockNumber}' IS DISTINCT FROM j.payload#>'{header,number}'
        OR j.payload#>'{log,blockHash}' IS DISTINCT FROM j.payload#>'{header,hash}'
        OR j.height IS NULL OR j.log_index IS NULL OR j.tx_hash IS NULL
        OR j.execution_key IS DISTINCT FROM '137:'||j.tx_hash||':'||j.log_index
        OR j.occurred_at IS DISTINCT FROM j.block_time
        OR j.expires_at IS DISTINCT FROM j.occurred_at+interval '30 seconds'
        THEN 'source_shape'
      WHEN j.expires_at>recorded_at OR j.lease_until>recorded_at THEN 'live'
      WHEN EXISTS (
        SELECT FROM polygon_live_activity.observations o
        WHERE (o.session_id,o.transaction_hash,o.log_index)=(sid,j.tx_hash,j.log_index)
      ) THEN 'personal_observation'
      WHEN EXISTS (
        SELECT FROM polygon_buy.admissions a
        WHERE (a.session_id,a.transaction_hash,a.log_index)=(sid,j.tx_hash,j.log_index)
      ) THEN 'financial_admission'
      WHEN EXISTS (
        SELECT FROM demo_delivery.archived_polygon_jobs a
        WHERE (a.session_id,a.signal_id)=(sid,j.signal_id)
      ) THEN 'preexisting_receipt'
      WHEN NOT EXISTS (
        SELECT FROM demo_delivery.fresh_polygon_blocks b
        CROSS JOIN LATERAL jsonb_array_elements(b.events) event
        WHERE (b.wallet,b.run_id,b.height,b.block_hash,b.parent_hash)=
          (source_wallet,source_run,j.height,j.payload#>>'{header,hash}',j.payload#>>'{header,parentHash}')
        AND event->>'executionKey'=j.execution_key AND event->'payload'=j.payload
      ) THEN 'missing_source_proof'
      ELSE 'archivable'
    END AS classification
  FROM decoded j;

  -- An independent intake record may carry an intent even before Activity.
  IF to_regclass('demo_delivery.pair_live_sources') IS NOT NULL THEN
    EXECUTE $intake$
      UPDATE pg_temp.expiry_archive_candidates c SET classification='independent_intake'
      FROM demo_delivery.pair_live_sources p
      WHERE (p.session_id,p.signal_id)=($1,c.signal_id) AND c.classification='archivable'
    $intake$ USING sid;
  END IF;
  SELECT count(*),count(*) FILTER(WHERE classification='archivable') INTO pending,eligible
  FROM pg_temp.expiry_archive_candidates;
  IF NOT apply THEN RETURN; END IF;
  IF (pending,eligible) IS DISTINCT FROM (expected_pending,expected_archived)
  THEN RAISE EXCEPTION 'Expected % pending and % archivable, found % and %',
    expected_pending,expected_archived,pending,eligible; END IF;

  INSERT INTO demo_delivery.archived_polygon_jobs(signal_id,session_id,archived_at)
  SELECT signal_id,sid,recorded_at FROM pg_temp.expiry_archive_candidates WHERE classification='archivable';
  GET DIAGNOSTICS touched=ROW_COUNT;
  IF touched<>eligible THEN RAISE EXCEPTION 'Archival receipt count changed'; END IF;

  UPDATE demo_delivery.jobs j
  SET finished_at=r.archived_at,finish_reason='archived',lease_token=NULL,lease_until=NULL
  FROM pg_temp.expiry_archive_candidates c
  JOIN demo_delivery.archived_polygon_jobs r ON r.signal_id=c.signal_id AND r.session_id=sid
  WHERE c.classification='archivable' AND (j.session_id,j.signal_id)=(r.session_id,r.signal_id)
    AND j.finished_at IS NULL AND (j.lease_until IS NULL OR j.lease_until<=recorded_at)
    AND r.archived_at=recorded_at;
  GET DIAGNOSTICS touched=ROW_COUNT;
  IF touched<>eligible OR live_buy_core.read_state(sid) IS DISTINCT FROM finance
     OR NOT EXISTS(SELECT FROM polygon.paper_sessions p WHERE p.id=sid AND to_jsonb(p)=to_jsonb(paper))
     OR NOT EXISTS(SELECT FROM polygon_live_activity.stream s WHERE s.session_id=sid AND to_jsonb(s)=to_jsonb(stream))
  THEN RAISE EXCEPTION 'Archival receipt, financial state, or stream changed'; END IF;
END
$archive$;

SELECT classification,count(*) AS jobs
FROM pg_temp.expiry_archive_candidates GROUP BY classification ORDER BY classification;
COMMIT;
