-- Search the small sets of blocking rows before visiting the older queue.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='55s';

DO $scope$
DECLARE f regprocedure:='demo_delivery.pair_live_prior_blocks(uuid,bigint)'::regprocedure;
BEGIN
 IF session_user<>'postgres'
 OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
 OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_window)
 OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
 OR (SELECT encode(sha256(convert_to(prosrc,'UTF8')),'hex') FROM pg_proc WHERE oid=f)
      IS DISTINCT FROM 'b09417aeca9673d240cc12b3f9126ae0706535e146f2b88bc31e57328ae3f53e'
 THEN RAISE EXCEPTION 'Unexpected closed predecessor scope'; END IF;
 EXECUTE replace(pg_get_functiondef(f),'FUNCTION demo_delivery.pair_live_prior_blocks(',
   'FUNCTION demo_delivery.closed_prior_blocks_stock(');
END $scope$;

CREATE INDEX closed_prior_unexpected_signal ON demo_delivery.signals (id)
 WHERE venue IS DISTINCT FROM 'polymarket' OR payload->>'kind' IS DISTINCT FROM 'polygon-finalized-buy';
CREATE INDEX closed_prior_live_signal ON demo_delivery.signals (expires_at,id)
 WHERE venue='polymarket' AND payload->>'kind'='polygon-finalized-buy';
CREATE INDEX closed_prior_raw_identity ON demo_delivery.signals
 ((payload#>>'{log,transactionHash}'),((payload#>>'{log,logIndex}')::numeric),id)
 WHERE venue='polymarket' AND payload->>'kind'='polygon-finalized-buy';
CREATE INDEX closed_prior_job_lease ON demo_delivery.jobs (session_id,lease_until,signal_id)
 WHERE finished_at IS NULL AND lease_until IS NOT NULL;
ANALYZE demo_delivery.signals;
ANALYZE demo_delivery.jobs;
REVOKE ALL ON FUNCTION demo_delivery.closed_prior_blocks_stock(uuid,bigint) FROM PUBLIC,polygon_executor;

CREATE OR REPLACE FUNCTION demo_delivery.pair_live_prior_blocks(sid uuid,sig bigint) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $prior$
 WITH pinned_window AS MATERIALIZED (
  SELECT polygon_prefix_replay.dedicated_signal_allowed($1,$2) AS permitted
 )
 SELECT EXISTS(
  SELECT FROM demo_delivery.signals s JOIN demo_delivery.jobs j ON j.signal_id=s.id
   WHERE j.session_id=$1 AND j.signal_id<$2 AND j.finished_at IS NULL
     AND (s.venue IS DISTINCT FROM 'polymarket' OR s.payload->>'kind' IS DISTINCT FROM 'polygon-finalized-buy')
 ) OR EXISTS(
  SELECT FROM demo_delivery.jobs j
   WHERE j.session_id=$1 AND j.signal_id<$2 AND j.finished_at IS NULL AND j.lease_until>statement_timestamp()
 ) OR EXISTS(
  SELECT FROM demo_delivery.signals s JOIN demo_delivery.jobs j ON j.signal_id=s.id
   WHERE s.venue='polymarket' AND s.payload->>'kind'='polygon-finalized-buy'
     AND s.expires_at>statement_timestamp() AND j.session_id=$1 AND j.signal_id<$2 AND j.finished_at IS NULL
     AND NOT (j.lease_token IS NULL AND j.lease_until IS NULL AND EXISTS (
       SELECT FROM polygon_prefix_replay.fresh_epoch_signals selected
       JOIN polygon_prefix_replay.fresh_epoch_signals earlier
          ON (earlier.epoch_id,earlier.wallet,earlier.source_run)=(selected.epoch_id,selected.wallet,selected.source_run)
       WHERE selected.signal_id=$2 AND earlier.signal_id=j.signal_id
         AND earlier.source_payload=s.payload AND (SELECT permitted FROM pinned_window) IS TRUE
     ))
     AND NOT EXISTS (
       SELECT FROM demo_delivery.pair_live_series_for_signal($2) c WHERE c.singleton
         AND ((s.payload#>>'{header,number}')::bigint<=c.after_height
              OR (s.payload#>>'{header,timestampSeconds}')::bigint*1000<c.start_ms))
 ) OR EXISTS(
  SELECT FROM polygon_buy.admissions a
  JOIN LATERAL (
    SELECT s.id FROM demo_delivery.signals s
    WHERE s.venue='polymarket' AND s.payload->>'kind'='polygon-finalized-buy'
      AND (s.payload#>>'{log,transactionHash}',(s.payload#>>'{log,logIndex}')::numeric)=(a.transaction_hash,a.log_index)
      AND s.id<$2 OFFSET 0
  ) s ON true
  JOIN demo_delivery.jobs j ON (j.session_id,j.signal_id)=($1,s.id) AND j.finished_at IS NULL
  WHERE a.session_id=$1 AND (a.kind='settle' OR a.expires_at>statement_timestamp()
       OR EXISTS(SELECT FROM polygon_buy.commands c WHERE (c.session_id,c.admission_id)=($1,a.id)))
 ) OR EXISTS(
  SELECT FROM live_buy_core.intents i JOIN polygon_live_activity.observations o
    ON (o.session_id,o.id)=(i.session_id,i.observation_id)
  JOIN LATERAL (
    SELECT s.id FROM demo_delivery.signals s
    WHERE s.venue='polymarket' AND s.payload->>'kind'='polygon-finalized-buy'
      AND (s.payload#>>'{log,transactionHash}',(s.payload#>>'{log,logIndex}')::numeric)=(o.transaction_hash,o.log_index)
      AND s.id<$2 OFFSET 0
  ) s ON true
  JOIN demo_delivery.jobs j ON (j.session_id,j.signal_id)=($1,s.id) AND j.finished_at IS NULL
  WHERE i.session_id=$1
 ) OR EXISTS(
  SELECT FROM live_buy_core.intents i JOIN demo_delivery.pair_live_sources l
    ON (l.session_id,l.observation_id)=(i.session_id,i.observation_id)
  JOIN demo_delivery.jobs j ON (j.session_id,j.signal_id)=($1,l.signal_id)
  WHERE i.session_id=$1 AND j.signal_id<$2 AND j.finished_at IS NULL
 ) OR EXISTS (
  SELECT FROM live_buy_core.intents i LEFT JOIN live_buy_core.executions x ON (x.session_id,x.intent_id)=(i.session_id,i.id)
  WHERE i.session_id=$1 AND x.intent_id IS NULL
 )
$prior$;

DO $verify$
DECLARE s uuid; sig bigint; old_started timestamptz; fast_started timestamptz;
        old_ms numeric:=0; fast_ms numeric:=0; a boolean; b boolean; sampled integer:=0;
BEGIN
 PERFORM polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
 FOR s IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
  IF polygon_prefix_replay.refresh(s) IS DISTINCT FROM true OR live_buy_core.valid(s) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'Existing financial history did not revalidate'; END IF;
  FOR sig IN SELECT signal_id FROM polygon_prefix_replay.dedicated_closed_pin_receipts ORDER BY signal_id DESC LIMIT 8 LOOP
   old_started:=clock_timestamp();
   a:=demo_delivery.closed_prior_blocks_stock(s,sig);
   old_ms:=old_ms+extract(epoch FROM clock_timestamp()-old_started)*1000;
   fast_started:=clock_timestamp();
   b:=demo_delivery.pair_live_prior_blocks(s,sig);
   fast_ms:=fast_ms+extract(epoch FROM clock_timestamp()-fast_started)*1000;
   IF a IS DISTINCT FROM b THEN RAISE EXCEPTION 'Predecessor report differs for %',sig; END IF;
   sampled:=sampled+1;
  END LOOP;
 END LOOP;
 RAISE NOTICE 'Predecessor parity on % scoped inputs, stock % ms, indexed % ms',
 sampled,round(old_ms,2),round(fast_ms,2);
END $verify$;
\if :apply
COMMIT;
\else
ROLLBACK;
\endif
