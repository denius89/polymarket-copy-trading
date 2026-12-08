-- Isolated candidate: complete an expired, fully reconciled personal Polymarket
-- demo without appending or rewriting a finance event or snapshot.
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='30s';

DO $scope$
BEGIN
 IF session_user<>'postgres' OR current_database()<>'shadow_v00'
 OR current_setting('cluster_name')<>'cct_polymarket_completion_replay'
 OR current_setting('listen_addresses')<>'' OR inet_server_addr() IS NOT NULL
 OR to_regprocedure('personal_settlement.valid(uuid)') IS NULL
 OR to_regprocedure('polygon_buy.item(polygon_live_activity.observations,polygon_live_activity.decisions)') IS NULL
 THEN RAISE EXCEPTION 'Isolated Polymarket completion replay required' USING ERRCODE='42501'; END IF;
END
$scope$;

SET LOCAL ROLE polygon_owner;
CREATE TABLE polygon_live.traded_completion_clearances(
 id uuid PRIMARY KEY,
 session_id uuid NOT NULL REFERENCES polygon.paper_sessions,
 ledger_version bigint NOT NULL CHECK(ledger_version>1),
 slot_generation bigint NOT NULL CHECK(slot_generation>0),
 stop_id uuid NOT NULL,
 evidence_sha256 text NOT NULL CHECK(evidence_sha256~'^[0-9a-f]{64}$'),
 approved_at timestamptz NOT NULL,
 FOREIGN KEY(session_id,stop_id) REFERENCES polygon_live_activity.operations(session_id,id)
);

CREATE TABLE polygon_live.traded_completions(
 session_id uuid PRIMARY KEY,
 user_id uuid NOT NULL,
 slot_id uuid NOT NULL,
 command_id uuid NOT NULL,
 login_id uuid NOT NULL REFERENCES v00_session.logins,
 clearance_id uuid NOT NULL UNIQUE REFERENCES polygon_live.traded_completion_clearances,
 ledger_version bigint NOT NULL CHECK(ledger_version>1),
 snapshot_id uuid NOT NULL,
 before_generation bigint NOT NULL CHECK(before_generation>0),
 after_generation bigint NOT NULL CHECK(after_generation=before_generation+1),
 completed_at timestamptz NOT NULL,
 UNIQUE(user_id,command_id),
 FOREIGN KEY(session_id,slot_id,user_id) REFERENCES polygon.paper_sessions(id,slot_id,user_id),
 FOREIGN KEY(session_id,snapshot_id) REFERENCES polygon.session_snapshots(session_id,id)
);
REVOKE ALL ON TABLE polygon_live.traded_completion_clearances,polygon_live.traded_completions
 FROM PUBLIC,polygon_executor;
CREATE TRIGGER immutable_clearance BEFORE UPDATE OR DELETE ON polygon_live.traded_completion_clearances
 FOR EACH ROW EXECUTE FUNCTION polygon.immutable_row();
CREATE TRIGGER immutable_traded_completion BEFORE UPDATE OR DELETE ON polygon_live.traded_completions
 FOR EACH ROW EXECUTE FUNCTION polygon.immutable_row();
CREATE TRIGGER immutable_clearance_truncate BEFORE TRUNCATE ON polygon_live.traded_completion_clearances
 FOR EACH STATEMENT EXECUTE FUNCTION polygon.immutable_row();
CREATE TRIGGER immutable_traded_completion_truncate BEFORE TRUNCATE ON polygon_live.traded_completions
 FOR EACH STATEMENT EXECUTE FUNCTION polygon.immutable_row();

CREATE FUNCTION polygon_live.traded_terminal_valid(sid uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog AS $fn$
 SELECT EXISTS(
   SELECT FROM polygon_live.traded_completions c
   JOIN polygon.paper_sessions p ON (p.id,p.user_id,p.slot_id)=(c.session_id,c.user_id,c.slot_id)
   JOIN polygon.users u ON u.id=c.user_id
   JOIN v00_session.logins l ON (l.id,l.actor_id)=(c.login_id,u.auth_actor_id)
   JOIN polygon_live.traded_completion_clearances a ON (a.id,a.session_id,a.ledger_version,a.slot_generation)
      =(c.clearance_id,c.session_id,c.ledger_version,c.before_generation)
   JOIN polygon.session_snapshots snap ON (snap.session_id,snap.version,snap.id)
      =(c.session_id,c.ledger_version,c.snapshot_id)
   JOIN live_buy_core.heads h ON (h.session_id,h.version)=(c.session_id,c.ledger_version)
   JOIN live_buy_core.snapshots core ON (core.session_id,core.version,core.id)
      =(c.session_id,c.ledger_version,c.snapshot_id)
   JOIN polygon_live_activity.stream st ON (st.session_id,st.last_operation_id)=(c.session_id,a.stop_id)
   JOIN polygon_live_activity.operations op ON (op.session_id,op.id)=(c.session_id,a.stop_id)
   WHERE c.session_id=sid AND p.lifecycle='completed'
     AND p.version=c.ledger_version AND p.current_snapshot_version=c.ledger_version
     AND p.current_ledger_sequence=c.ledger_version AND p.updated_at=snap.as_of
     AND p.evaluation_deadline_at<=a.approved_at AND a.approved_at<=c.completed_at
     AND c.completed_at<a.approved_at+interval '5 minutes'
     AND st.status='stopped' AND op.kind='stop'
     AND op.request->>'status'='stopped' AND op.result->>'status'='stopped'
     AND NOT EXISTS(SELECT FROM polygon_live.completions old WHERE old.session_id=sid)
 )
$fn$;

CREATE FUNCTION polygon_live.traded_completion_ready(sid uuid, stop_id uuid) RETURNS boolean
LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $fn$
DECLARE has_manual_work boolean;
BEGIN
 IF to_regnamespace('polygon_close') IS NOT NULL THEN
   IF to_regclass('polygon_close.active_sells') IS NULL THEN RETURN false; END IF;
   EXECUTE 'SELECT EXISTS(SELECT FROM polygon_close.active_sells WHERE session_id=$1)'
   INTO has_manual_work USING sid;
   IF has_manual_work THEN RETURN false; END IF;
 END IF;

 RETURN EXISTS(
   SELECT FROM polygon.paper_sessions p
   JOIN polygon.user_session_slots sl ON (sl.id,sl.user_id,sl.current_session_id)=(p.slot_id,p.user_id,p.id)
   JOIN polygon_buy.bindings b ON b.session_id=p.id
   JOIN live_buy_core.scopes sc ON (sc.session_id,sc.owner_id,sc.release_id)=(p.id,p.user_id,b.run_id)
   JOIN live_buy_core.heads h ON (h.session_id,h.version)=(p.id,p.version)
   JOIN live_buy_core.snapshots core ON (core.session_id,core.version)=(p.id,p.version)
   JOIN polygon.session_snapshots snap ON (snap.session_id,snap.version,snap.id)=(p.id,p.version,core.id)
   JOIN polygon_live_activity.stream st ON (st.session_id,st.last_operation_id)=(p.id,stop_id)
   JOIN polygon_live_activity.operations op ON (op.session_id,op.id)=(p.id,stop_id)
   WHERE p.id=sid AND sc.venue='polymarket' AND p.lifecycle='active' AND p.version>1
     AND p.control_state='paper_copying' AND p.evaluation_deadline_at<=statement_timestamp()
     AND p.current_snapshot_version=p.version AND p.current_ledger_sequence=p.version
     AND st.status='stopped' AND op.kind='stop'
     AND op.request->>'status'='stopped' AND op.result->>'status'='stopped'
     AND snap.reserved_n=0 AND snap.position_count=0 AND snap.position_cost_n=0
     AND core.data->'reservedCash'=live_buy_core.q(0,1)
     AND core.data->'freeCash'=live_buy_core.q(snap.free_n,snap.free_d)
     AND jsonb_typeof(core.data->'positions')='array'
     AND NOT EXISTS (SELECT FROM jsonb_array_elements(core.data->'positions') x(item)
       WHERE live_buy_core.cmp(x.item->'quantity',live_buy_core.q(0,1)) IS DISTINCT FROM 0
          OR live_buy_core.cmp(x.item->'reserved',live_buy_core.q(0,1)) IS DISTINCT FROM 0)
     AND EXISTS(SELECT FROM live_buy_core.executions e WHERE e.session_id=sid)
     AND NOT EXISTS(SELECT FROM live_buy_core.positions x WHERE x.session_id=sid
       AND (x.quantity<>live_buy_core.q(0,1) OR x.reserved<>live_buy_core.q(0,1) OR x.cost<>live_buy_core.q(0,1)))
     AND NOT EXISTS(SELECT FROM live_buy_core.intents i WHERE i.session_id=sid
       AND NOT EXISTS(SELECT FROM live_buy_core.executions e WHERE (e.session_id,e.intent_id)=(i.session_id,i.id)))
     AND NOT EXISTS(SELECT FROM polygon_buy.admissions a WHERE a.session_id=sid
       AND a.expires_at>statement_timestamp())
     AND NOT EXISTS(SELECT FROM demo_delivery.jobs j WHERE j.session_id=sid AND j.finished_at IS NULL)
     AND NOT EXISTS(SELECT FROM polygon_live_activity.decisions d
       JOIN polygon_live_activity.observations o ON (o.session_id,o.id)=(d.session_id,d.observation_id)
       WHERE d.session_id=sid AND d.status='pending'
       AND coalesce(polygon_buy.item(o,d)#>>'{decision,status}','unknown') NOT IN ('filled','skipped'))
     AND NOT EXISTS(SELECT FROM pg_stat_activity pg
       WHERE pg.datname=current_database() AND pg.usename IN (
         SELECT a.writer_role FROM polygon_live_activity.assignments a WHERE a.session_id=sid
         UNION SELECT a.issuer_role FROM polygon_buy.issuer_scopes a WHERE a.session_id=sid
         UNION SELECT a.issuer_role FROM personal_settlement.issuer_scopes a WHERE a.session_id=sid))
     AND polygon_live_activity.state_valid(sid) IS TRUE
     AND polygon_live_activity.bound_state_valid(sid) IS TRUE
     AND polygon_live_activity.calls_valid(sid) IS TRUE
     AND personal_settlement.valid(sid) IS TRUE
     AND polygon.session_valid(sid) IS TRUE
 );
END
$fn$;

-- This digest binds the operator's separately retained evidence that the scoped
-- processes and unresolved host markers were reconciled. Clients cannot issue it.
CREATE FUNCTION polygon_live.approve_traded_completion(
 sid uuid, expected_version bigint, expected_generation bigint, stop_id uuid, evidence_sha256 text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $fn$
DECLARE clearance uuid:=gen_random_uuid(); approved timestamptz;
BEGIN
 IF session_user<>'postgres' OR current_setting('transaction_isolation')<>'serializable'
 THEN RAISE EXCEPTION 'Completion operator required' USING ERRCODE='42501'; END IF;
 IF NOT EXISTS(SELECT FROM polygon.paper_sessions p JOIN polygon.user_session_slots sl
     ON (sl.id,sl.user_id,sl.current_session_id)=(p.slot_id,p.user_id,p.id)
     WHERE p.id=sid AND (p.version,sl.generation)=(expected_version,expected_generation))
 OR polygon_live.traded_completion_ready(sid,stop_id) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'Session is not reconciled for completion' USING ERRCODE='55000'; END IF;
 approved:=clock_timestamp();
 INSERT INTO polygon_live.traded_completion_clearances
 VALUES(clearance,sid,expected_version,expected_generation,stop_id,evidence_sha256,approved);
 RETURN clearance;
END
$fn$;

-- Preserve the installed legacy branches and reject an unreviewed definition.
DO $overlay$
DECLARE source text; anchor text; old_shape text;
BEGIN
 SELECT pg_get_expr(conbin,conrelid) INTO STRICT old_shape FROM pg_constraint
 WHERE conrelid='polygon.paper_sessions'::regclass AND conname='buy_closed_shape' AND contype='c';
 IF position('paper_copying' IN old_shape)=0 OR position('evaluation_deadline_at' IN old_shape)=0
 THEN RAISE EXCEPTION 'Unexpected paper session shape'; END IF;
 EXECUTE 'ALTER TABLE polygon.paper_sessions DROP CONSTRAINT buy_closed_shape';
 EXECUTE format($check$ALTER TABLE polygon.paper_sessions ADD CONSTRAINT buy_closed_shape CHECK
  ((%s) OR (version>1 AND current_snapshot_version=version AND current_ledger_sequence=version
    AND lifecycle='completed' AND control_state='paper_copying' AND created_at=started_at
    AND updated_at>=started_at AND evaluation_deadline_at>started_at
    AND deadline_calculation_version='paper-evaluation-deadline-v1'))$check$,old_shape);

 source:=pg_get_functiondef('polygon_live.slot_valid(uuid)'::regprocedure);
 anchor:='IF s.lifecycle=''active'' THEN';
 IF cardinality(string_to_array(source,anchor))<>2
 THEN RAISE EXCEPTION 'Unexpected slot validator'; END IF;
 EXECUTE replace(source,anchor,$change$IF EXISTS(SELECT FROM polygon_live.traded_completions WHERE session_id=s.id) THEN
   IF c.id IS NOT NULL OR NOT polygon_live.traded_terminal_valid(s.id)
     OR NOT EXISTS(SELECT FROM polygon_live.traded_completions tc WHERE tc.session_id=s.id
        AND tc.before_generation=gen AND tc.after_generation=gen+1)
   THEN RETURN false; END IF;
   gen:=gen+1;
  ELSIF s.lifecycle='active' THEN$change$);

 source:=pg_get_functiondef('polygon_buy.session_valid(uuid)'::regprocedure);
 anchor:='OR s.lifecycle<>''active''';
 IF cardinality(string_to_array(source,anchor))<>2
 THEN RAISE EXCEPTION 'Unexpected financial validator'; END IF;
 EXECUTE replace(source,anchor,$change$OR (s.lifecycle<>'active'
   AND polygon_live.traded_terminal_valid(sid) IS DISTINCT FROM true)$change$);

 source:=pg_get_functiondef('polygon_live.session_write_guard()'::regprocedure);
 anchor:='IF TG_OP=''DELETE'' THEN';
 IF cardinality(string_to_array(source,anchor))<>2 OR position('polygon_buy.bindings' IN source)=0
 THEN RAISE EXCEPTION 'Unexpected lifecycle writer'; END IF;
 EXECUTE replace(source,anchor,$change$IF TG_OP='UPDATE'
  AND EXISTS(SELECT FROM polygon_live.traded_completions c WHERE c.session_id=OLD.id) THEN
   IF NEW.lifecycle<>'completed' OR OLD.lifecycle<>'active' OR OLD.version<=1
    OR (to_jsonb(NEW)-'lifecycle') IS DISTINCT FROM (to_jsonb(OLD)-'lifecycle')
   THEN RAISE EXCEPTION 'Traded completion cannot change financial history' USING ERRCODE='23514'; END IF;
   RETURN NEW;
 END IF;
 IF TG_OP='DELETE' THEN$change$);
END
$overlay$;

CREATE FUNCTION polygon_live.enforce_traded_completion() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $fn$
BEGIN
 IF polygon_live.traded_terminal_valid(NEW.session_id) IS DISTINCT FROM true
 OR polygon_live.slot_valid(NEW.user_id) IS DISTINCT FROM true
 OR polygon.session_valid(NEW.session_id) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'Incomplete traded lifecycle bundle' USING ERRCODE='23514'; END IF;
 RETURN NULL;
END
$fn$;
CREATE CONSTRAINT TRIGGER enforce_traded_completion AFTER INSERT ON polygon_live.traded_completions
 DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION polygon_live.enforce_traded_completion();

CREATE FUNCTION polygon.complete_traded_demo_v1(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $fn$
DECLARE a jsonb; sid uuid; cid uuid; uid uuid; clearance uuid; expected_version bigint; expected_generation bigint;
        s polygon.paper_sessions; sl polygon.user_session_slots; approved polygon_live.traded_completion_clearances;
        terminal polygon_live.traded_completions; completed timestamptz;
BEGIN
 IF current_setting('transaction_isolation')<>'serializable'
 THEN RAISE EXCEPTION 'Serializable completion required' USING ERRCODE='25001'; END IF;
 IF polygon.exact_keys(p,ARRAY['auth','session_id','client_command_id','expected_session_version',
      'expected_slot_generation','clearance_id']) IS DISTINCT FROM true
 OR polygon.uuid_text(p->>'session_id') IS DISTINCT FROM true
 OR polygon.uuid_text(p->>'client_command_id') IS DISTINCT FROM true
 OR polygon.uuid_text(p->>'clearance_id') IS DISTINCT FROM true
 OR polygon.version_text(p->>'expected_session_version') IS DISTINCT FROM true
 OR polygon.version_text(p->>'expected_slot_generation') IS DISTINCT FROM true
 THEN RETURN polygon.err('INVALID_REQUEST',400); END IF;
 a:=polygon.guard(p->'auth'); IF a->>'http'<>'200' THEN RETURN a; END IF;
 sid:=(p->>'session_id')::uuid; cid:=(p->>'client_command_id')::uuid;
 uid:=(a->>'user_id')::uuid; clearance:=(p->>'clearance_id')::uuid;
 expected_version:=(p->>'expected_session_version')::bigint;
 expected_generation:=(p->>'expected_slot_generation')::bigint;

 SELECT * INTO sl FROM polygon.user_session_slots WHERE user_id=uid FOR UPDATE;
 SELECT * INTO s FROM polygon.paper_sessions WHERE id=sid AND user_id=uid FOR UPDATE;
 IF s.id IS NULL THEN RETURN polygon.err('RESOURCE_NOT_FOUND',404); END IF;
 SELECT * INTO terminal FROM polygon_live.traded_completions WHERE user_id=uid AND command_id=cid;
 IF terminal.session_id IS NOT NULL THEN
   IF (terminal.session_id,terminal.clearance_id,terminal.ledger_version,terminal.before_generation)
      IS DISTINCT FROM (sid,clearance,expected_version,expected_generation)
   THEN RETURN polygon.err('KEY_REUSE_CONFLICT',409); END IF;
   IF polygon_live.traded_terminal_valid(sid) IS DISTINCT FROM true
   THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
 ELSE
   IF s.lifecycle<>'active' OR s.version<>expected_version OR sl.current_session_id IS DISTINCT FROM sid
      OR sl.generation IS DISTINCT FROM expected_generation
   THEN RETURN polygon.err('VERSION_CONFLICT',409); END IF;
   SELECT * INTO approved FROM polygon_live.traded_completion_clearances c
   WHERE (c.id,c.session_id,c.ledger_version,c.slot_generation)=(clearance,sid,expected_version,expected_generation);
   IF approved.id IS NULL THEN RETURN polygon.err('SESSION_NOT_SETTLED',409); END IF;
   PERFORM FROM polygon_live_activity.stream WHERE session_id=sid FOR UPDATE;
   PERFORM FROM live_buy_core.heads WHERE session_id=sid FOR UPDATE;
   IF polygon_live.traded_completion_ready(sid,approved.stop_id) IS DISTINCT FROM true
   THEN RETURN polygon.err('SESSION_NOT_SETTLED',409); END IF;
   completed:=clock_timestamp();
   IF completed>=approved.approved_at+interval '5 minutes'
   THEN RETURN polygon.err('SESSION_NOT_SETTLED',409); END IF;

   INSERT INTO polygon_live.traded_completions
   SELECT sid,uid,sl.id,cid,(a->>'login_id')::uuid,clearance,s.version,snap.id,
          sl.generation,sl.generation+1,completed
   FROM polygon.session_snapshots snap WHERE (snap.session_id,snap.version)=(sid,s.current_snapshot_version)
   RETURNING * INTO STRICT terminal;
   UPDATE polygon.paper_sessions SET lifecycle='completed' WHERE id=sid;
   UPDATE polygon.user_session_slots SET current_session_id=NULL,generation=terminal.after_generation WHERE id=sl.id;
 END IF;
 RETURN jsonb_build_object('http',200,'status','committed','clientCommandId',terminal.command_id,
   'completedAt',v00_session.utc(date_trunc('milliseconds',terminal.completed_at)),
   'sessionId',terminal.session_id,'snapshotId',terminal.snapshot_id,
   'sessionVersion',terminal.ledger_version::text,'snapshotVersion',terminal.ledger_version::text,
   'releasedSlotGeneration',terminal.after_generation::text);
END
$fn$;

REVOKE ALL ON FUNCTION polygon_live.traded_terminal_valid(uuid),
 polygon_live.traded_completion_ready(uuid,uuid),polygon_live.enforce_traded_completion(),
 polygon_live.approve_traded_completion(uuid,bigint,bigint,uuid,text),
 polygon.complete_traded_demo_v1(jsonb) FROM PUBLIC,polygon_executor;
GRANT EXECUTE ON FUNCTION polygon.complete_traded_demo_v1(jsonb) TO polygon_executor;
COMMIT;
