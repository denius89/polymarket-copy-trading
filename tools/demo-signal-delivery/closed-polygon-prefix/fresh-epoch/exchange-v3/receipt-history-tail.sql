-- Sealed Oracle pair only. Bind pre-book validation to the immutable prefix.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='55s';

DO $scope$
BEGIN
 IF session_user<>'postgres'
  OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
  OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_window)
  OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
  OR (SELECT count(*) FROM polygon_prefix_replay.sessions x
      WHERE x.certificate=polygon_prefix_replay.current_stamp(x.sid))<>2
 THEN RAISE EXCEPTION 'Expected the sealed two-session validation database'; END IF;
END $scope$;

SET LOCAL ROLE polygon_owner;

CREATE TABLE live_buy_core.closed_book_history_seal(
 sid uuid PRIMARY KEY, signal_id bigint NOT NULL, lease uuid NOT NULL,
 version bigint NOT NULL, snapshot uuid NOT NULL, history bytea NOT NULL,
 positions bytea NOT NULL, environment jsonb NOT NULL
);
CREATE TABLE live_buy_core.closed_book_history_attempt(
 tx xid8 NOT NULL, sid uuid NOT NULL, prior bigint NOT NULL,
 history bytea NOT NULL, positions bytea NOT NULL, intent_id uuid NOT NULL, reserve_id uuid NOT NULL, settle_id uuid NOT NULL,
 PRIMARY KEY(tx,sid)
);
REVOKE ALL ON live_buy_core.closed_book_history_seal,live_buy_core.closed_book_history_attempt FROM PUBLIC,polygon_executor;

-- Remove only the two exact new commands and the new intent when comparing the
-- tail's prefix. Every other row, including historical limit revisions, must
-- still be identical. Head and the mutable positions are checked separately.
CREATE FUNCTION live_buy_core.closed_book_history_hash(sid uuid,iid uuid,rc uuid,sc uuid,base bigint)
 RETURNS bytea LANGUAGE sql STABLE SET search_path=pg_catalog AS $digest$
 WITH prior(kind,item) AS (
   SELECT 'scope',to_jsonb(x) FROM live_buy_core.scopes x WHERE x.session_id=sid
   UNION ALL SELECT 'limit',to_jsonb(x) FROM live_buy_core.closed_pair_limit_revisions x WHERE x.session_id=sid
   UNION ALL SELECT 'intent',to_jsonb(x) FROM live_buy_core.intents x WHERE x.session_id=sid AND x.id IS DISTINCT FROM iid
   UNION ALL SELECT 'execution',to_jsonb(x) FROM live_buy_core.executions x WHERE x.session_id=sid
     AND ((x.intent_id,x.command_id,x.version) IS DISTINCT FROM (iid,sc,base+2))
   UNION ALL SELECT 'fill',to_jsonb(x) FROM live_buy_core.fills x WHERE x.session_id=sid AND x.intent_id IS DISTINCT FROM iid
   UNION ALL SELECT 'lot',to_jsonb(x) FROM live_buy_core.lots x WHERE x.session_id=sid AND x.intent_id IS DISTINCT FROM iid
   UNION ALL SELECT 'reservation',to_jsonb(x) FROM live_buy_core.reservation_events x WHERE x.session_id=sid AND x.intent_id IS DISTINCT FROM iid
   UNION ALL SELECT 'posting',to_jsonb(x) FROM live_buy_core.journal_entries x WHERE x.session_id=sid AND x.intent_id IS DISTINCT FROM iid
   UNION ALL SELECT 'receipt',to_jsonb(x) FROM live_buy_core.receipts x WHERE x.session_id=sid AND NOT (
      x.intent_id IS NOT DISTINCT FROM iid AND (
       (x.command_id,x.version,x.kind) IS NOT DISTINCT FROM (rc,base+1,'reserve'::text)
       OR (x.command_id,x.version,x.kind) IS NOT DISTINCT FROM (sc,base+2,'settle'::text)))
   UNION ALL SELECT 'audit',to_jsonb(x) FROM live_buy_core.audit x WHERE x.session_id=sid AND x.command_id IS DISTINCT FROM rc AND x.command_id IS DISTINCT FROM sc
   UNION ALL SELECT 'outbox',to_jsonb(x) FROM live_buy_core.outbox x WHERE x.session_id=sid AND x.command_id IS DISTINCT FROM rc AND x.command_id IS DISTINCT FROM sc
   UNION ALL SELECT 'snapshot',to_jsonb(x) FROM live_buy_core.snapshots x WHERE x.session_id=sid
     AND x.version IS DISTINCT FROM base+1 AND x.version IS DISTINCT FROM base+2
 )
 SELECT sha256(convert_to(coalesce(jsonb_agg(jsonb_build_array(kind,item) ORDER BY kind COLLATE "C",item)::text,'[]'),'UTF8')) FROM prior
$digest$;

CREATE FUNCTION live_buy_core.closed_book_positions_hash(sid uuid) RETURNS bytea
 LANGUAGE sql STABLE SET search_path=pg_catalog AS $digest$
 SELECT sha256(convert_to(coalesce(jsonb_agg(to_jsonb(p) ORDER BY p.condition_id COLLATE "C",p.token_id COLLATE "C")::text,'[]'),'UTF8'))
 FROM live_buy_core.positions p WHERE p.session_id=sid
$digest$;

CREATE FUNCTION live_buy_core.closed_book_history_invalidate() RETURNS event_trigger
 LANGUAGE plpgsql SET search_path=pg_catalog AS $ddl$
BEGIN DELETE FROM live_buy_core.closed_book_history_seal; END
$ddl$;

CREATE FUNCTION live_buy_core.closed_book_validation_environment() RETURNS jsonb
 LANGUAGE sql STABLE SET search_path=pg_catalog AS $env$
 SELECT jsonb_build_array(pg_postmaster_start_time(),current_setting('DateStyle'),current_setting('TimeZone'),
     current_setting('lc_time'),t.oid,t.ctid::text,t.xmin::text)
 FROM pg_event_trigger t WHERE t.evtname='closed_book_history_ddl' AND t.evtenabled='A'
     AND t.evttags IS NULL AND t.evtfoid='live_buy_core.closed_book_history_invalidate()'::regprocedure
     AND current_setting('session_replication_role')='origin'
$env$;

CREATE FUNCTION live_buy_core.closed_book_seal(sid uuid,sig bigint,token uuid,expected bigint) RETURNS void
 LANGUAGE plpgsql SET search_path=pg_catalog AS $seal$
DECLARE version bigint; snapshot_id uuid; environment jsonb;
BEGIN
 IF current_setting('transaction_isolation')<>'serializable' OR NOT EXISTS (
   SELECT FROM demo_delivery.jobs j WHERE (j.session_id,j.signal_id,j.lease_token)=(sid,sig,token)
     AND j.finished_at IS NULL AND j.lease_until>clock_timestamp()
 ) THEN RAISE EXCEPTION 'No active certified buy lease' USING ERRCODE='40001'; END IF;
 SELECT h.version,s.id INTO STRICT version,snapshot_id
 FROM live_buy_core.heads h JOIN live_buy_core.snapshots s USING(session_id,version)
 WHERE h.session_id=sid FOR UPDATE OF h;
 environment:=live_buy_core.closed_book_validation_environment();
 IF version IS DISTINCT FROM expected OR environment IS NULL
  OR polygon_buy.session_valid(sid) IS DISTINCT FROM true OR polygon_buy.command_valid(sid) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'Unable to certify the portfolio before the book' USING ERRCODE='40001'; END IF;
 INSERT INTO live_buy_core.closed_book_history_seal VALUES(sid,sig,token,version,snapshot_id,
   live_buy_core.closed_book_history_hash(sid,NULL,NULL,NULL,NULL),live_buy_core.closed_book_positions_hash(sid),environment)
 ON CONFLICT ON CONSTRAINT closed_book_history_seal_pkey DO UPDATE
 SET signal_id=EXCLUDED.signal_id,lease=EXCLUDED.lease,version=EXCLUDED.version,snapshot=EXCLUDED.snapshot,
     history=EXCLUDED.history,positions=EXCLUDED.positions,environment=EXCLUDED.environment;
END $seal$;

CREATE FUNCTION live_buy_core.closed_book_begin(sid uuid,sig bigint,token uuid,q jsonb) RETURNS void
 LANGUAGE plpgsql SET search_path=pg_catalog AS $check$
DECLARE seal live_buy_core.closed_book_history_seal; version bigint; snapshot_id uuid;
 iid uuid:=(q->>'intentId')::uuid; rc uuid:=(q->>'reserveCommandId')::uuid; sc uuid:=(q->>'settleCommandId')::uuid;
BEGIN
 SELECT * INTO STRICT seal FROM live_buy_core.closed_book_history_seal x
 WHERE (x.sid,x.signal_id,x.lease)=(closed_book_begin.sid,sig,token) FOR UPDATE;
 PERFORM FROM polygon.paper_sessions p WHERE p.id=sid FOR UPDATE;
 SELECT h.version,s.id INTO STRICT version,snapshot_id
 FROM live_buy_core.heads h JOIN live_buy_core.snapshots s USING(session_id,version)
 WHERE h.session_id=sid FOR UPDATE OF h;
 IF current_setting('transaction_isolation')<>'serializable' OR
   (q->>'sessionId',q#>>'{estimate,evidence,sourceProof,signalId}',q->>'expectedVersion')
       IS DISTINCT FROM (sid::text,sig::text,version::text)
   OR (version,snapshot_id) IS DISTINCT FROM (seal.version,seal.snapshot)
   OR seal.environment IS DISTINCT FROM live_buy_core.closed_book_validation_environment()
   OR seal.history IS DISTINCT FROM live_buy_core.closed_book_history_hash(sid,NULL,NULL,NULL,NULL)
   OR seal.positions IS DISTINCT FROM live_buy_core.closed_book_positions_hash(sid)
   OR iid IS NULL OR rc IS NULL OR sc IS NULL OR rc=sc
   OR EXISTS(SELECT FROM live_buy_core.intents x WHERE x.session_id=sid AND x.id=iid)
   OR EXISTS(SELECT FROM live_buy_core.receipts x WHERE x.session_id=sid AND x.command_id IN(rc,sc))
 THEN RAISE EXCEPTION 'The certified financial prefix changed' USING ERRCODE='40001'; END IF;
 INSERT INTO live_buy_core.closed_book_history_attempt
 VALUES(pg_current_xact_id(),sid,version,seal.history,seal.positions,iid,rc,sc);
END $check$;

CREATE FUNCTION live_buy_core.closed_book_finish(target_sid uuid) RETURNS void
 LANGUAGE plpgsql SET search_path=pg_catalog AS $check$
BEGIN
 DELETE FROM live_buy_core.closed_book_history_attempt
 WHERE (tx,sid)=(pg_current_xact_id_if_assigned(),target_sid);
 IF NOT FOUND THEN RAISE EXCEPTION 'Missing validated tail marker' USING ERRCODE='23514'; END IF;
 DELETE FROM live_buy_core.closed_book_history_seal WHERE sid=target_sid;
END $check$;

REVOKE ALL ON FUNCTION live_buy_core.closed_book_history_hash(uuid,uuid,uuid,uuid,bigint),
 live_buy_core.closed_book_positions_hash(uuid),live_buy_core.closed_book_validation_environment(),
 live_buy_core.closed_book_history_invalidate(),live_buy_core.closed_book_seal(uuid,bigint,uuid,bigint),
 live_buy_core.closed_book_begin(uuid,bigint,uuid,jsonb),live_buy_core.closed_book_finish(uuid) FROM PUBLIC,polygon_executor;

DO $compile$
DECLARE source text; tail text; needle text; entry regprocedure:='live_buy_core.valid(uuid)'::regprocedure;
BEGIN
 SELECT prosrc INTO STRICT source FROM pg_proc WHERE oid=entry AND proowner='polygon_owner'::regrole AND NOT prosecdef;
 IF encode(sha256(convert_to(source,'UTF8')),'hex')<>'792455ed56be1eb1bf6f10f107141812a5121e3d05b215d296dfad672bd91e27'
 THEN RAISE EXCEPTION 'Unexpected stock portfolio verifier'; END IF;
 tail:=source;
 FOREACH needle IN ARRAY ARRAY[
  'FROM live_buy_core.snapshots WHERE session_id=sid ORDER BY version LOOP',
  'FROM live_buy_core.receipts WHERE session_id=sid LOOP',
  'FROM live_buy_core.intents WHERE session_id=sid LOOP'
 ] LOOP
  IF cardinality(string_to_array(tail,needle))<>2
  THEN RAISE EXCEPTION 'Unexpected portfolio verifier loop'; END IF;
  tail:=replace(tail,needle,replace(needle,'WHERE session_id=sid','WHERE session_id=sid AND version>prior_version'));
 END LOOP;
 EXECUTE format('CREATE FUNCTION live_buy_core.closed_book_tail_valid(sid uuid,prior_version bigint)
    RETURNS boolean LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS %L',tail);
 EXECUTE replace(pg_get_functiondef(entry),'FUNCTION live_buy_core.valid(', 'FUNCTION live_buy_core.closed_book_full_valid(');
END $compile$;

REVOKE ALL ON FUNCTION live_buy_core.closed_book_full_valid(uuid),live_buy_core.closed_book_tail_valid(uuid,bigint)
 FROM PUBLIC,polygon_executor;

CREATE OR REPLACE FUNCTION live_buy_core.valid(sid uuid) RETURNS boolean
 LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $verify$
DECLARE a live_buy_core.closed_book_history_attempt; version bigint;
BEGIN
 SELECT * INTO a FROM live_buy_core.closed_book_history_attempt x
 WHERE (x.tx,x.sid)=(pg_current_xact_id_if_assigned(),valid.sid);
 IF NOT FOUND THEN RETURN live_buy_core.closed_book_full_valid(sid); END IF;
 SELECT h.version INTO STRICT version FROM live_buy_core.heads h WHERE h.session_id=sid;
 IF version=a.prior THEN
  RETURN (a.history=live_buy_core.closed_book_history_hash(sid,NULL,NULL,NULL,NULL)
     AND a.positions=live_buy_core.closed_book_positions_hash(sid)) IS TRUE;
 END IF;
 RETURN (version=a.prior+2
   AND EXISTS(SELECT FROM live_buy_core.receipts r
      WHERE (r.session_id,r.intent_id,r.command_id,r.version,r.kind)=(sid,a.intent_id,a.reserve_id,a.prior+1,'reserve'))
   AND EXISTS(SELECT FROM live_buy_core.receipts r
      WHERE (r.session_id,r.intent_id,r.command_id,r.version,r.kind)=(sid,a.intent_id,a.settle_id,a.prior+2,'settle'))
   AND a.history=live_buy_core.closed_book_history_hash(sid,a.intent_id,a.reserve_id,a.settle_id,a.prior)
   AND live_buy_core.closed_book_tail_valid(sid,a.prior)) IS TRUE;
END $verify$;
RESET ROLE;

CREATE EVENT TRIGGER closed_book_history_ddl ON ddl_command_start
 EXECUTE FUNCTION live_buy_core.closed_book_history_invalidate();
ALTER EVENT TRIGGER closed_book_history_ddl ENABLE ALWAYS;

DO $connect$
DECLARE f regprocedure; body text; needle text;
BEGIN
 f:='demo_delivery.pair_live_certified_claim(uuid,bigint,jsonb)'::regprocedure;
 IF (SELECT encode(sha256(convert_to(prosrc,'UTF8')),'hex') FROM pg_proc WHERE oid=f)
      IS DISTINCT FROM '3fd7db248520d2740132118c07747a794c1dfe68543d3da11dc0702d91bdb2f2'
 THEN RAISE EXCEPTION 'Unexpected certified claim'; END IF;
 body:=pg_get_functiondef(f);
 needle:=' RETURN jsonb_build_object(''signalId'',sig::text,''observationId'',source.observation_id,';
 IF cardinality(string_to_array(body,needle))<>2 THEN RAISE EXCEPTION 'Unexpected claim result'; END IF;
 EXECUTE replace(body,needle,E' PERFORM live_buy_core.closed_book_seal(sid,sig,token,h);\n'||needle);
 f:='demo_delivery.pair_live_certified_apply(uuid,text,bigint,uuid)'::regprocedure;
 IF (SELECT encode(sha256(convert_to(prosrc,'UTF8')),'hex') FROM pg_proc WHERE oid=f)
      IS DISTINCT FROM '49ffaa011f602b08908fc83df653d2baa83a5187ae3ff97bc816c44f10350215'
 THEN RAISE EXCEPTION 'Unexpected certified apply'; END IF;
 body:=pg_get_functiondef(f);
 needle:=' checked:=demo_delivery.pair_certified_account_scope(sid);';
 IF cardinality(string_to_array(body,needle))<>2 THEN RAISE EXCEPTION 'Unexpected apply entry'; END IF;
 body:=replace(body,needle,E' PERFORM live_buy_core.closed_book_begin(sid,sig,lease,quote);\n'||needle);
 needle:=' PERFORM polygon_buy.flush_verified_purchase(sid);';
 IF cardinality(string_to_array(body,needle))<>2 THEN RAISE EXCEPTION 'Unexpected apply validation'; END IF;
 EXECUTE replace(body,needle,needle||E'\n PERFORM live_buy_core.closed_book_finish(sid);');
END $connect$;

\if :apply
DO $revalidate$
DECLARE s uuid;
BEGIN
 PERFORM polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
 FOR s IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
  IF polygon_prefix_replay.refresh(s) IS DISTINCT FROM true
    OR live_buy_core.valid(s) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'Unchanged history did not revalidate'; END IF;
 END LOOP;
END $revalidate$;
COMMIT;
\else
ROLLBACK;
\endif
