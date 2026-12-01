-- Native load lab only. Certify the previous version and validate only the
-- exact reserve+settle extension. Other writes revoke the proof or use full validation.
BEGIN;
SET LOCAL search_path=pg_catalog;
DO $$
BEGIN
 IF current_database() !~ '^(postgres|pm_portfolio_([0-9]|1[0-5]))$'
    OR current_setting('listen_addresses')<>'' OR inet_server_addr() IS NOT NULL
    OR current_setting('data_directory') NOT LIKE '%/cct-pm-portfolios-%/pg'
    OR to_regprocedure('live_buy_core.research_tail_valid(uuid,bigint)') IS NULL
    OR to_regprocedure('live_buy_core.flush_portfolio_graph(uuid)') IS NULL
    OR EXISTS (SELECT FROM live_buy_core.scopes)
 THEN RAISE EXCEPTION 'Expected the disposable native portfolio workload'; END IF;
END $$;

CREATE TABLE live_buy_core.portfolio_verified_head (
 sid uuid PRIMARY KEY,
 version bigint NOT NULL,
 snapshot uuid NOT NULL,
 boot timestamptz NOT NULL
);
CREATE TABLE live_buy_core.portfolio_tail_attempt (
 tx xid8 NOT NULL,
 sid uuid NOT NULL,
 version bigint NOT NULL,
 intent uuid NOT NULL,
 reserve_command uuid NOT NULL,
 settle_command uuid NOT NULL,
 condition_id text NOT NULL,
 token_id text NOT NULL,
 dirty boolean NOT NULL DEFAULT false,
 PRIMARY KEY(tx,sid)
);
CREATE TABLE live_buy_core.portfolio_tail_guard (
 singleton boolean PRIMARY KEY CHECK (singleton),
 event_identity jsonb NOT NULL,
 date_style text NOT NULL,
 time_zone text NOT NULL,
 time_locale text NOT NULL
);
REVOKE ALL ON live_buy_core.portfolio_verified_head,live_buy_core.portfolio_tail_attempt,
 live_buy_core.portfolio_tail_guard FROM PUBLIC;

CREATE FUNCTION live_buy_core.portfolio_tail_revoke() RETURNS event_trigger
 LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
 DELETE FROM live_buy_core.portfolio_tail_guard;
 DELETE FROM live_buy_core.portfolio_verified_head;
END $$;

CREATE FUNCTION live_buy_core.portfolio_tail_identity() RETURNS jsonb
 LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
 SELECT jsonb_build_array(t.oid::text,t.xmin::text,t.ctid::text,p.oid::text,p.xmin::text,p.ctid::text)
 FROM pg_event_trigger t JOIN pg_proc p ON p.oid=t.evtfoid
 WHERE t.evtname='portfolio_tail_contract_ddl' AND t.evtenabled='A' AND t.evttags IS NULL
   AND t.evtevent='ddl_command_start' AND t.evtfoid='live_buy_core.portfolio_tail_revoke()'::regprocedure
$$;

CREATE FUNCTION live_buy_core.portfolio_tail_enabled() RETURNS boolean
 LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
 SELECT EXISTS (SELECT FROM live_buy_core.portfolio_tail_guard
  WHERE singleton AND event_identity=live_buy_core.portfolio_tail_identity()
    AND (date_style,time_zone,time_locale)=(current_setting('DateStyle'),current_setting('TimeZone'),current_setting('lc_time')))
 AND current_setting('session_replication_role')='origin'
$$;

CREATE FUNCTION live_buy_core.portfolio_note_tail_change() RETURNS trigger
 LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE target_sid uuid; attempt live_buy_core.portfolio_tail_attempt; allowed boolean:=false;
        current_tx xid8:=pg_current_xact_id_if_assigned();
BEGIN
 IF TG_OP='TRUNCATE' THEN
  DELETE FROM live_buy_core.portfolio_verified_head;
  UPDATE live_buy_core.portfolio_tail_attempt SET dirty=true WHERE tx=current_tx;
  RETURN NULL;
 END IF;
 target_sid:=COALESCE(NEW.session_id,OLD.session_id);
 SELECT * INTO attempt FROM live_buy_core.portfolio_tail_attempt WHERE (tx,sid)=(current_tx,target_sid);
 IF attempt.sid IS NOT NULL AND NOT attempt.dirty AND current_setting('session_replication_role')='origin' THEN
  IF TG_OP='INSERT' THEN
   CASE TG_TABLE_NAME
    WHEN 'intents' THEN allowed:=(NEW.id,NEW.command_id,NEW.version,NEW.condition_id,NEW.token_id)=
          (attempt.intent,attempt.reserve_command,attempt.version+1,attempt.condition_id,attempt.token_id);
    WHEN 'executions' THEN allowed:=(NEW.intent_id,NEW.command_id,NEW.version)=
          (attempt.intent,attempt.settle_command,attempt.version+2);
    WHEN 'fills','lots','reservation_events','journal_entries' THEN allowed:=NEW.intent_id=attempt.intent;
    WHEN 'audit','outbox' THEN allowed:=NEW.command_id IN (attempt.reserve_command,attempt.settle_command);
    WHEN 'receipts' THEN allowed:=NEW.intent_id=attempt.intent AND (NEW.command_id,NEW.version,NEW.kind)
          IN ((attempt.reserve_command,attempt.version+1,'reserve'),(attempt.settle_command,attempt.version+2,'settle'));
    WHEN 'snapshots' THEN allowed:=NEW.version IN (attempt.version+1,attempt.version+2);
    WHEN 'positions' THEN allowed:=(NEW.condition_id,NEW.token_id)=(attempt.condition_id,attempt.token_id);
    ELSE allowed:=false;
   END CASE;
  ELSIF TG_OP='UPDATE' AND NEW.session_id=OLD.session_id THEN
   CASE TG_TABLE_NAME
    WHEN 'heads' THEN allowed:=NEW.version=OLD.version+1
          AND NEW.version IN (attempt.version+1,attempt.version+2);
    WHEN 'positions' THEN allowed:=to_jsonb(NEW)=to_jsonb(OLD)
          OR (NEW.condition_id,NEW.token_id,OLD.condition_id,OLD.token_id)=
             (attempt.condition_id,attempt.token_id,attempt.condition_id,attempt.token_id);
    ELSE allowed:=false;
   END CASE;
  END IF;
 END IF;
 IF allowed IS NOT TRUE THEN
  DELETE FROM live_buy_core.portfolio_verified_head WHERE sid=target_sid;
  UPDATE live_buy_core.portfolio_tail_attempt SET dirty=true WHERE (tx,sid)=(current_tx,target_sid);
  IF TG_OP='UPDATE' AND OLD.session_id IS DISTINCT FROM NEW.session_id THEN
   DELETE FROM live_buy_core.portfolio_verified_head WHERE sid=OLD.session_id;
   UPDATE live_buy_core.portfolio_tail_attempt SET dirty=true WHERE (tx,sid)=(current_tx,OLD.session_id);
  END IF;
 END IF;
 RETURN NULL;
END $$;

DO $$
DECLARE rel text;
BEGIN
 FOREACH rel IN ARRAY ARRAY['scopes','intents','executions','fills','lots','reservation_events','journal_entries',
                            'receipts','audit','outbox','snapshots','heads','positions']
 LOOP
  EXECUTE format('CREATE TRIGGER portfolio_note_tail AFTER INSERT OR UPDATE OR DELETE ON live_buy_core.%I
       FOR EACH ROW EXECUTE FUNCTION live_buy_core.portfolio_note_tail_change()',rel);
  EXECUTE format('CREATE TRIGGER portfolio_truncate_tail AFTER TRUNCATE ON live_buy_core.%I
       FOR EACH STATEMENT EXECUTE FUNCTION live_buy_core.portfolio_note_tail_change()',rel);
  EXECUTE format('ALTER TABLE live_buy_core.%I ENABLE ALWAYS TRIGGER portfolio_note_tail',rel);
  EXECUTE format('ALTER TABLE live_buy_core.%I ENABLE ALWAYS TRIGGER portfolio_truncate_tail',rel);
 END LOOP;
END $$;

CREATE FUNCTION live_buy_core.portfolio_require_tail_completion() RETURNS trigger
 LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
 IF EXISTS (SELECT FROM live_buy_core.portfolio_tail_attempt WHERE (tx,sid)=(NEW.tx,NEW.sid))
 THEN RAISE EXCEPTION 'Incomplete portfolio tail attempt' USING ERRCODE='23514'; END IF;
 RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER portfolio_tail_completed AFTER INSERT ON live_buy_core.portfolio_tail_attempt
 DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION live_buy_core.portfolio_require_tail_completion();

-- Certify before the wave releases the order book. The same full validator
-- and head lock are used when a single account has to be recertified.
CREATE FUNCTION live_buy_core.portfolio_seed_verified_head(target_sid uuid) RETURNS boolean
 LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE base bigint; snapshot_id uuid;
BEGIN
 IF current_setting('transaction_isolation')<>'serializable' OR NOT live_buy_core.portfolio_tail_enabled()
 THEN RETURN false; END IF;
 SELECT h.version,s.id INTO STRICT base,snapshot_id FROM live_buy_core.heads h
 JOIN live_buy_core.snapshots s USING(session_id,version) WHERE h.session_id=target_sid FOR UPDATE OF h;
 IF live_buy_core.valid(target_sid) IS DISTINCT FROM true THEN RETURN false; END IF;
 INSERT INTO live_buy_core.portfolio_verified_head VALUES(target_sid,base,snapshot_id,pg_postmaster_start_time())
 ON CONFLICT(sid) DO UPDATE SET version=EXCLUDED.version,snapshot=EXCLUDED.snapshot,boot=EXCLUDED.boot;
 RETURN true;
END $$;

CREATE FUNCTION live_buy_core.portfolio_begin_tail(target_sid uuid, request jsonb, settle_command uuid)
 RETURNS boolean LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE base bigint; snapshot_id uuid;
BEGIN
 IF current_setting('transaction_isolation')<>'serializable' OR NOT live_buy_core.portfolio_tail_enabled()
 THEN RETURN false; END IF;
 IF live_buy_core.shape(request,'reserve') IS DISTINCT FROM true OR settle_command IS NULL
    OR settle_command=(request->>'commandId')::uuid THEN RETURN false; END IF;
 SELECT h.version,s.id INTO STRICT base,snapshot_id FROM live_buy_core.heads h
 JOIN live_buy_core.snapshots s USING(session_id,version) WHERE h.session_id=target_sid FOR UPDATE OF h;
 IF base::text IS DISTINCT FROM request->>'expectedVersion' THEN RETURN false; END IF;
 IF NOT EXISTS (SELECT FROM live_buy_core.portfolio_verified_head
   WHERE sid=target_sid AND (version,snapshot,boot)=(base,snapshot_id,pg_postmaster_start_time()))
    AND live_buy_core.portfolio_seed_verified_head(target_sid) IS DISTINCT FROM true
 THEN RETURN false; END IF;
 INSERT INTO live_buy_core.portfolio_tail_attempt
 VALUES(pg_current_xact_id(),target_sid,base,(request->>'intentId')::uuid,(request->>'commandId')::uuid,
       settle_command,request->>'conditionId',request->>'tokenId');
 RETURN true;
END $$;

CREATE FUNCTION live_buy_core.portfolio_finish_tail(target_sid uuid) RETURNS boolean
 LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE attempt live_buy_core.portfolio_tail_attempt; head_version bigint; snapshot_id uuid;
        may_extend boolean:=false;
BEGIN
 SELECT * INTO attempt FROM live_buy_core.portfolio_tail_attempt
 WHERE (tx,sid)=(pg_current_xact_id_if_assigned(),target_sid);
 IF attempt.sid IS NULL THEN
  PERFORM live_buy_core.flush_portfolio_graph(target_sid);
  RETURN false;
 END IF;
 IF NOT attempt.dirty AND live_buy_core.portfolio_tail_enabled() AND EXISTS (
   SELECT FROM live_buy_core.portfolio_verified_head old
    WHERE old.sid=target_sid AND old.version=attempt.version AND old.boot=pg_postmaster_start_time())
 THEN may_extend:=live_buy_core.research_tail_valid(target_sid,attempt.version) IS TRUE; END IF;
 IF may_extend THEN
  INSERT INTO live_buy_core.portfolio_graph_flush VALUES (attempt.tx,target_sid);
  SET CONSTRAINTS live_buy_core.complete_graph IMMEDIATE;
  DELETE FROM live_buy_core.portfolio_graph_flush WHERE tx=attempt.tx;
 ELSE
  PERFORM live_buy_core.flush_portfolio_graph(target_sid);
 END IF;
 SELECT h.version,s.id INTO STRICT head_version,snapshot_id FROM live_buy_core.heads h
 JOIN live_buy_core.snapshots s USING(session_id,version) WHERE h.session_id=target_sid;
 INSERT INTO live_buy_core.portfolio_verified_head VALUES(target_sid,head_version,snapshot_id,pg_postmaster_start_time())
 ON CONFLICT(sid) DO UPDATE SET version=EXCLUDED.version,snapshot=EXCLUDED.snapshot,boot=EXCLUDED.boot;
 DELETE FROM live_buy_core.portfolio_tail_attempt WHERE (tx,sid)=(attempt.tx,attempt.sid);
 RETURN may_extend;
END $$;

REVOKE ALL ON FUNCTION live_buy_core.portfolio_tail_revoke(),live_buy_core.portfolio_tail_identity(),
 live_buy_core.portfolio_tail_enabled(),live_buy_core.portfolio_note_tail_change(),
 live_buy_core.portfolio_require_tail_completion(),live_buy_core.portfolio_seed_verified_head(uuid),
 live_buy_core.portfolio_begin_tail(uuid,jsonb,uuid),live_buy_core.portfolio_finish_tail(uuid) FROM PUBLIC;

CREATE EVENT TRIGGER portfolio_tail_contract_ddl ON ddl_command_start EXECUTE FUNCTION live_buy_core.portfolio_tail_revoke();
ALTER EVENT TRIGGER portfolio_tail_contract_ddl ENABLE ALWAYS;
INSERT INTO live_buy_core.portfolio_tail_guard
 VALUES(true,live_buy_core.portfolio_tail_identity(),current_setting('DateStyle'),current_setting('TimeZone'),current_setting('lc_time'));
COMMIT;
