-- Exact two-demo reconciliation after the confirmed unsuccessful run.
-- Operator first runs with apply=false. No financial or cursor writes.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='30s';
SELECT set_config('polygon_prefix_replay.close_47555_apply',:'apply'::boolean::text,true) AS apply_mode \gset

DO $guard$
BEGIN
 IF session_user<>'postgres' OR current_user<>'postgres'
 OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
 OR (SELECT array_agg(id ORDER BY id) FROM polygon.paper_sessions) IS DISTINCT FROM
    ARRAY['2d3c94e5-31f0-42fb-a93e-0b822f602cc1'::uuid,'a43fb6ea-3855-4dc2-a43e-dfabad9887f1'::uuid]
 OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
 OR EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database() AND usename<>'postgres')
 OR NOT EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_pin p
    JOIN polygon_prefix_replay.dedicated_signal_window w USING(singleton)
    JOIN polygon_prefix_replay.fresh_epoch_signals es ON es.signal_id=p.signal_id
    WHERE (w.cluster_id,p.signal_id,p.execution_key)=('7716872950267547674',47555,
      '137:0xdb7f7da1cde2aedb26d48cd68796eed58a96fa52babdaf90cbda87cef5a6e3b4:142')
      AND p.source_payload=es.source_payload AND p.expires_at<statement_timestamp())
 OR md5(pg_get_functiondef('demo_delivery.pair_archive_observation_id(uuid,jsonb,jsonb,boolean)'::regprocedure))
    <>'a2887a888fd279ba2620faca82ee0898'
 OR md5(pg_get_functiondef('demo_delivery.polygon_waiting_valid(uuid,jsonb,boolean)'::regprocedure))
    <>'89658bddcd29305326206559fcb3d6b7'
 THEN RAISE EXCEPTION 'Unexpected sealed pair or expired source' USING ERRCODE='42501'; END IF;
END $guard$;

CREATE TABLE polygon_prefix_replay.closed_failed_buy_47555 (
 session_id uuid PRIMARY KEY REFERENCES polygon.paper_sessions(id), signal_id bigint NOT NULL CHECK(signal_id=47555),
 observation_id uuid UNIQUE NOT NULL, lease_token uuid NOT NULL, finished_at timestamptz NOT NULL,
 reason text NOT NULL CHECK(reason IN ('book_unavailable','purchase_serialization_rollback')),
 execution_id text,
 CHECK ((reason='purchase_serialization_rollback')=(execution_id IS NOT NULL)),
 FOREIGN KEY(session_id,signal_id,observation_id)
   REFERENCES demo_delivery.pair_live_sources(session_id,signal_id,observation_id)
);
REVOKE ALL ON TABLE polygon_prefix_replay.closed_failed_buy_47555 FROM PUBLIC,polygon_executor;
CREATE TRIGGER immutable_closed_failed_buy_47555 BEFORE UPDATE OR DELETE OR TRUNCATE
 ON polygon_prefix_replay.closed_failed_buy_47555 FOR EACH STATEMENT
 EXECUTE FUNCTION polygon_prefix_replay.dedicated_keep_signal();
ALTER TABLE polygon_prefix_replay.closed_failed_buy_47555 ENABLE ALWAYS TRIGGER immutable_closed_failed_buy_47555;

CREATE FUNCTION polygon_prefix_replay.failed_buy_47555_matches(sid uuid,sig bigint,oid uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
 SELECT EXISTS(SELECT FROM polygon_prefix_replay.closed_failed_buy_47555 r
 JOIN demo_delivery.jobs j ON (j.session_id,j.signal_id,j.finished_at)=(r.session_id,r.signal_id,r.finished_at)
 WHERE (r.session_id,r.signal_id,r.observation_id)=(sid,sig,oid)
 AND j.finish_reason='acknowledged' AND j.lease_token IS NULL AND j.lease_until IS NULL)
$$;
REVOKE ALL ON FUNCTION polygon_prefix_replay.failed_buy_47555_matches(uuid,bigint,uuid) FROM PUBLIC,polygon_executor;
DO $$ BEGIN
 IF EXISTS(SELECT FROM pg_proc p WHERE p.oid IN (
   'demo_delivery.polygon_waiting_valid(uuid,jsonb,boolean)'::regprocedure,
   'demo_delivery.pair_archive_observation_id(uuid,jsonb,jsonb,boolean)'::regprocedure)
   AND NOT has_function_privilege(p.proowner,
     'polygon_prefix_replay.failed_buy_47555_matches(uuid,bigint,uuid)','EXECUTE'))
 THEN RAISE EXCEPTION 'Native archive checker cannot read the terminal receipt'; END IF;
END $$;

DO $archive$
DECLARE identity_body text:=pg_get_functiondef('demo_delivery.pair_archive_observation_id(uuid,jsonb,jsonb,boolean)'::regprocedure);
 waiting_body text:=pg_get_functiondef('demo_delivery.polygon_waiting_valid(uuid,jsonb,boolean)'::regprocedure);
 prior_identity constant text:=' IF demo_delivery.pair_archive_unused_quote(sid,src.observation_id,statement_timestamp()) THEN';
 prior_waiting constant text:='AND (NOT initial OR (j.finished_at IS NULL';
BEGIN
 IF cardinality(string_to_array(identity_body,prior_identity))<>2
 OR cardinality(string_to_array(waiting_body,prior_waiting))<>2
 THEN RAISE EXCEPTION 'The native archive adapter does not match'; END IF;
 EXECUTE replace(identity_body,prior_identity,
  ' IF polygon_prefix_replay.failed_buy_47555_matches(sid,sig.id,src.observation_id) THEN RETURN src.observation_id; END IF;'
  ||E'\n'||prior_identity);
 EXECUTE replace(waiting_body,prior_waiting,
  'AND (NOT initial OR ((j.finished_at IS NULL OR polygon_prefix_replay.failed_buy_47555_matches(o.session_id,j.signal_id,o.id))');
END $archive$;

CREATE FUNCTION polygon_prefix_replay.project_failed_buy_47555() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE receipt polygon_prefix_replay.closed_failed_buy_47555;
BEGIN
 SELECT * INTO receipt FROM polygon_prefix_replay.closed_failed_buy_47555 r
 WHERE (r.session_id,r.observation_id)=(NEW.session_id,NEW.observation_id);
 IF NOT FOUND THEN RETURN NEW; END IF;
 IF NEW.status IS DISTINCT FROM 'pending'
 OR NEW.checks->>'executionAdmission' IS DISTINCT FROM 'awaiting_quote'
 OR NEW.checks#>>'{evidence,signalId}' IS DISTINCT FROM receipt.signal_id::text
 OR demo_delivery.polygon_waiting_valid(NEW.observation_id,NEW.checks->'evidence',false) IS DISTINCT FROM true
 OR polygon_prefix_replay.failed_buy_47555_matches(NEW.session_id,receipt.signal_id,NEW.observation_id) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'Deferred source outcome identity changed' USING ERRCODE='23514'; END IF;
 IF receipt.reason='purchase_serialization_rollback' THEN
  INSERT INTO demo_delivery.pair_confirmed_rollbacks
   (session_id,signal_id,observation_id,execution_id,lease,reason,server_sqlstate,recorded_at)
   VALUES(receipt.session_id,receipt.signal_id,receipt.observation_id,receipt.execution_id,
     receipt.lease_token,receipt.reason,'40001',receipt.finished_at);
 END IF;
 INSERT INTO demo_delivery.polygon_waiting_outcomes(session_id,signal_id,observation_id,reason,completed_at)
  VALUES(receipt.session_id,receipt.signal_id,receipt.observation_id,
    CASE receipt.reason WHEN 'purchase_serialization_rollback' THEN 'copy_decision_unavailable'
      ELSE receipt.reason END,receipt.finished_at);
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION polygon_prefix_replay.project_failed_buy_47555() FROM PUBLIC,polygon_executor;
CREATE TRIGGER project_failed_buy_47555 AFTER INSERT ON polygon_live_activity.decisions
 FOR EACH ROW EXECUTE FUNCTION polygon_prefix_replay.project_failed_buy_47555();

DO $close$
DECLARE observed record; recorded_at timestamptz:=clock_timestamp(); hits integer:=0;
        balance_digest constant text:='c59ea5ce898718bfc576f05f2f0278cf3708567c6acba5aff3e1b438eadd7386';
        digest text; archived_id uuid;
BEGIN
 SELECT encode(sha256(convert_to(jsonb_agg(live_buy_core.read_state(id) ORDER BY id)::text,'UTF8')),'hex')
 INTO digest FROM polygon.paper_sessions;
 IF digest IS DISTINCT FROM balance_digest THEN RAISE EXCEPTION 'Original account finance changed'; END IF;
 FOR observed IN
 SELECT j.session_id,j.signal_id,j.lease_token,j.lease_until,src.observation_id,
        s.payload->'log' raw_log,s.payload->'header' header,
        quote.n quotes,quote.execution_id,admission.n admissions,admission.valid_reserve
 FROM demo_delivery.jobs j JOIN demo_delivery.signals s ON s.id=j.signal_id
 JOIN polygon_prefix_replay.dedicated_signal_pin p ON (p.signal_id,p.source_payload)=(s.id,s.payload)
 JOIN demo_delivery.pair_live_sources src ON (src.session_id,src.signal_id,src.raw_log,src.header,src.execution_key)=
      (j.session_id,s.id,s.payload->'log',s.payload->'header',s.execution_key)
 CROSS JOIN LATERAL (
   SELECT count(*) n,max(q.execution_id) execution_id FROM polygon_buy.verified_quotes q
   WHERE q.session_id=j.session_id AND q.quote->>'observationId'=src.observation_id::text
     AND q.quote->'normalizedLog'=src.raw_log AND q.quote#>>'{estimate,evidence,sourceProof,signalId}'=s.id::text
 ) quote
 CROSS JOIN LATERAL (
   SELECT count(*) n,bool_and(a.kind='reserve' AND a.expires_at<=recorded_at AND NOT EXISTS(
      SELECT FROM polygon_buy.commands c WHERE (c.session_id,c.admission_id)=(a.session_id,a.id))) valid_reserve
   FROM polygon_buy.admissions a WHERE (a.session_id,a.transaction_hash,a.log_index)=
      (j.session_id,src.raw_log->>'transactionHash',(src.raw_log->>'logIndex')::numeric)
 ) admission
 WHERE j.signal_id=47555 AND j.finished_at IS NULL AND j.lease_token IS NOT NULL AND j.lease_until<=recorded_at
   AND demo_delivery.pair_live_canonical(j.session_id,s.id)
   AND NOT EXISTS(SELECT FROM polygon_live_activity.observations o WHERE o.id=src.observation_id)
   AND NOT EXISTS(SELECT FROM live_buy_core.intents i WHERE i.session_id=j.session_id
        AND (i.observation_id=src.observation_id OR i.pair_live_signal_id=47555))
   AND NOT EXISTS(SELECT FROM demo_delivery.polygon_waiting_outcomes o
        WHERE (o.session_id,o.signal_id)=(j.session_id,j.signal_id))
 ORDER BY j.session_id FOR UPDATE OF j
 LOOP
   IF observed.session_id='2d3c94e5-31f0-42fb-a93e-0b822f602cc1' THEN
    IF observed.quotes<>0 OR observed.admissions<>0 THEN RAISE EXCEPTION 'Unexpected A finance evidence'; END IF;
    INSERT INTO polygon_prefix_replay.closed_failed_buy_47555 VALUES
      (observed.session_id,47555,observed.observation_id,observed.lease_token,recorded_at,'book_unavailable',NULL);
   ELSE
    IF observed.quotes<>1 OR observed.admissions<>1 OR observed.valid_reserve IS DISTINCT FROM true
       OR observed.execution_id IS DISTINCT FROM 'c4b7d5e3ff9cf159ab6ed4baf49893fbec7e2280e6fbb8caf51890e81821b4e9'
    THEN RAISE EXCEPTION 'Unexpected B finance evidence'; END IF;
    INSERT INTO polygon_prefix_replay.closed_failed_buy_47555 VALUES (observed.session_id,47555,
       observed.observation_id,observed.lease_token,recorded_at,'purchase_serialization_rollback',observed.execution_id);
   END IF;
   UPDATE demo_delivery.jobs SET finish_reason='acknowledged',finished_at=recorded_at,lease_token=NULL,lease_until=NULL
   WHERE (session_id,signal_id,lease_token)=(observed.session_id,47555,observed.lease_token)
     AND finished_at IS NULL;
   IF NOT FOUND THEN RAISE EXCEPTION 'Delivery changed during reconciliation'; END IF;
   archived_id:=demo_delivery.pair_archive_observation_id(observed.session_id,observed.raw_log,observed.header,true);
   IF archived_id IS DISTINCT FROM observed.observation_id THEN RAISE EXCEPTION 'Native archive rejects the receipt'; END IF;
   hits:=hits+1;
 END LOOP;
 SELECT encode(sha256(convert_to(jsonb_agg(live_buy_core.read_state(id) ORDER BY id)::text,'UTF8')),'hex')
 INTO digest FROM polygon.paper_sessions;
 IF hits<>2 OR digest IS DISTINCT FROM balance_digest THEN RAISE EXCEPTION 'Reconciliation affected an unexpected state'; END IF;
END $close$;

SELECT left(session_id::text,4) AS demo,signal_id,reason,finished_at FROM polygon_prefix_replay.closed_failed_buy_47555 ORDER BY session_id;
\if :apply
COMMIT;
\else
ROLLBACK;
\endif
