-- Derive the two new ExchangeV3 snapshots from the certified account state.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='90s';

DO $scope$
BEGIN
 IF session_user<>'postgres'
 OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
 OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_window)
 OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
 OR (SELECT count(*) FROM pg_inherits WHERE inhparent='live_buy_core.intents'::regclass)<>2
 THEN RAISE EXCEPTION 'Expected the isolated partitioned demo'; END IF;
END $scope$;

SET LOCAL ROLE polygon_owner;
CREATE FUNCTION live_buy_core.closed_snapshot_delta(sid uuid,iid uuid,v bigint,sn uuid,base jsonb,day date) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $delta$
DECLARE i live_buy_core.intents; e live_buy_core.executions; zone text; closing boolean;
 z jsonb:=live_buy_core.q(0,1); acquired jsonb:=z; cost jsonb:=z; fees jsonb:=z;
 position_reserve jsonb:=z; cash_reserve jsonb:=z; cash jsonb; reserved jsonb;
 row_position jsonb; positions jsonb; days jsonb; fill_count integer; off_day boolean;
BEGIN
 SELECT * INTO i FROM live_buy_core.intents WHERE (session_id,id)=(sid,iid);
 IF NOT FOUND OR base IS NULL OR base->>'sessionId' IS DISTINCT FROM sid::text
    OR base->>'version' IS DISTINCT FROM (i.version-1)::text OR i.quota_day IS DISTINCT FROM day
    OR v NOT IN (i.version,i.version+1) THEN RETURN NULL; END IF;
 SELECT timezone_name INTO STRICT zone FROM live_buy_core.scopes WHERE session_id=sid;
 IF (i.admitted_at AT TIME ZONE zone)::date<>day THEN RETURN NULL; END IF;
 closing:=v=i.version+1;
 IF closing THEN
  SELECT * INTO e FROM live_buy_core.executions WHERE (session_id,intent_id,version)=(sid,iid,v);
  IF NOT FOUND OR (e.settled_at AT TIME ZONE zone)::date<>day THEN RETURN NULL; END IF;
  SELECT count(*),bool_or((f.executed_at AT TIME ZONE zone)::date<>day),
         live_buy_core.sumq(f.notional),live_buy_core.sumq(f.cash_fee),live_buy_core.sumq(f.net)
  INTO fill_count,off_day,cost,fees,acquired
  FROM live_buy_core.fills f WHERE (f.session_id,f.intent_id)=(sid,iid);
  IF fill_count=0 OR off_day IS DISTINCT FROM false THEN RETURN NULL; END IF;
 ELSE
  position_reserve:=i.notional;
  cash_reserve:=i.reserved_cash;
 END IF;
 SELECT p.value INTO row_position FROM jsonb_array_elements(base->'positions') p
 WHERE (p.value->>'conditionId',p.value->>'tokenId')=(i.condition_id,i.token_id);
 row_position:=jsonb_build_object('conditionId',i.condition_id,'tokenId',i.token_id,
  'cost',live_buy_core.addq(coalesce(row_position->'cost',z),cost),
  'quantity',live_buy_core.addq(coalesce(row_position->'quantity',z),acquired),
  'reserved',live_buy_core.addq(coalesce(row_position->'reserved',z),position_reserve));
 SELECT jsonb_agg(p ORDER BY p->>'conditionId' COLLATE "C",p->>'tokenId' COLLATE "C") INTO positions
 FROM (SELECT p.value AS p FROM jsonb_array_elements(base->'positions') p
       WHERE (p.value->>'conditionId',p.value->>'tokenId')<>(i.condition_id,i.token_id)
       UNION ALL SELECT row_position) next_positions;
 IF NOT EXISTS(SELECT FROM jsonb_array_elements(base->'daily') d WHERE d.value->>'day'=day::text)
 THEN RETURN NULL; END IF;
 SELECT jsonb_agg(CASE WHEN d.value->>'day'=day::text THEN d.value||jsonb_build_object(
   'used',live_buy_core.addq(d.value->'used',cost),
   'reserved',live_buy_core.addq(d.value->'reserved',position_reserve))
   ELSE d.value END ORDER BY (d.value->>'day')::date) INTO days
 FROM jsonb_array_elements(base->'daily') d;
 cash:=live_buy_core.subq(base->'cash',live_buy_core.addq(cost,fees));
 reserved:=live_buy_core.addq(base->'reservedCash',cash_reserve);
 RETURN base||jsonb_build_object('version',v::text,'snapshotId',sn,
   'cash',cash,'reservedCash',reserved,'freeCash',live_buy_core.subq(cash,reserved),
   'cashExpenses',live_buy_core.addq(base->'cashExpenses',fees),'positions',positions,'daily',days);
END $delta$;

CREATE FUNCTION live_buy_core.closed_snapshot_from_seal(sid uuid,v bigint,sn uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $delta$
 SELECT live_buy_core.closed_snapshot_delta(x.sid,x.intent_id,$2,$3,s.reserve_state,s.reserve_day)
 FROM live_buy_core.closed_book_history_attempt x
 JOIN live_buy_core.closed_book_history_seal s
 ON (s.sid,s.version,s.history,s.commands)=(x.sid,x.prior,x.history,x.commands)
 WHERE (x.tx,x.sid)=(pg_current_xact_id_if_assigned(),$1) AND $2 IN(x.prior+1,x.prior+2)
$delta$;
REVOKE ALL ON FUNCTION live_buy_core.closed_snapshot_delta(uuid,uuid,bigint,uuid,jsonb,date),
 live_buy_core.closed_snapshot_from_seal(uuid,bigint,uuid) FROM PUBLIC,polygon_executor;

DO $compile$
DECLARE f regprocedure; def text; body text; needle text;
BEGIN
 f:='live_buy_core.compute_state(uuid,bigint,uuid)'::regprocedure;
 SELECT prosrc INTO STRICT body FROM pg_proc WHERE oid=f;
 IF encode(sha256(convert_to(body,'UTF8')),'hex')<>'f9649b415bb9e59e6825b99b5b016b7d0eb6fc52135fa9e2873b4e4104a7a498'
 THEN RAISE EXCEPTION 'Unexpected stock state dispatch'; END IF;
 def:=pg_get_functiondef(f);
 needle:='live_buy_core.compute_state_at(sid,v,snapshot_id,live_buy_core.event_time(sid,v))';
 IF cardinality(string_to_array(def,needle))<>2 THEN RAISE EXCEPTION 'Unexpected state calculation'; END IF;
 EXECUTE replace(def,needle,'coalesce(live_buy_core.closed_snapshot_from_seal(sid,v,snapshot_id),'||needle||')');

 f:='live_buy_core.snapshot(uuid,bigint)'::regprocedure;
 SELECT prosrc INTO STRICT body FROM pg_proc WHERE oid=f;
 IF encode(sha256(convert_to(body,'UTF8')),'hex')<>'16b96774ddb3f2edb372834225d9b616ff7aa078cde68cc02392e5c5d954c449'
 THEN RAISE EXCEPTION 'Unexpected stock snapshot writer'; END IF;
 def:=pg_get_functiondef(f);
 def:=replace(def,'st jsonb;p jsonb;', 'st jsonb;p jsonb; affected_condition text; affected_token text;');
 def:=replace(def,'st:=live_buy_core.compute_state(sid,v,sn);',$snapshot$
 st:=live_buy_core.closed_snapshot_from_seal(sid,v,sn);
 IF st IS NULL THEN
  st:=live_buy_core.compute_state_at(sid,v,sn,live_buy_core.event_time(sid,v));
 ELSE
  SELECT i.condition_id,i.token_id INTO STRICT affected_condition,affected_token
  FROM live_buy_core.closed_book_history_attempt x JOIN live_buy_core.intents i
    ON (i.session_id,i.id)=(x.sid,x.intent_id)
  WHERE (x.sid,x.tx)=(snapshot.sid,pg_current_xact_id_if_assigned());
 END IF;$snapshot$);
 needle:='SELECT value FROM jsonb_array_elements(st->''positions'') LOOP';
 EXECUTE replace(def,needle,$position$SELECT value FROM jsonb_array_elements(st->'positions')
  WHERE affected_condition IS NULL OR (value->>'conditionId',value->>'tokenId')=(affected_condition,affected_token) LOOP$position$);

 f:='live_buy_core.closed_book_begin(uuid,bigint,uuid,jsonb)'::regprocedure;
 SELECT prosrc INTO STRICT body FROM pg_proc WHERE oid=f;
 IF encode(sha256(convert_to(body,'UTF8')),'hex')<>'2e39ed65a7469a36dc873215a21e9b574ea99ff08e7467026b67fd866e5d80c5'
 THEN RAISE EXCEPTION 'Unexpected active transaction guard'; END IF;
 def:=pg_get_functiondef(f);
 needle:='OR seal.positions IS DISTINCT FROM live_buy_core.closed_book_positions_hash(sid)';
 EXECUTE replace(def,needle,needle||E'\n   OR seal.commands IS DISTINCT FROM live_buy_core.closed_book_command_hash(sid,NULL,NULL)');
END $compile$;

DO $marker$
BEGIN
 IF (SELECT encode(sha256(convert_to(prosrc,'UTF8')),'hex') FROM pg_proc
     WHERE oid='polygon_buy.command_valid(uuid)'::regprocedure)<>'f5a5c8fcdd7cd51ba8600b37a884a435c2468fb798d75fc9c71adce952a4e532'
 THEN RAISE EXCEPTION 'Unexpected command verifier'; END IF;
END $marker$;
CREATE OR REPLACE FUNCTION polygon_buy.command_valid(sid uuid) RETURNS boolean
LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $verify$
DECLARE a live_buy_core.closed_book_history_attempt; version bigint;
BEGIN
 SELECT * INTO a FROM live_buy_core.closed_book_history_attempt x
 WHERE (x.tx,x.sid)=(pg_current_xact_id_if_assigned(),command_valid.sid);
 IF NOT FOUND THEN RETURN polygon_buy.closed_book_command_full(sid); END IF;
 SELECT h.version INTO STRICT version FROM live_buy_core.heads h WHERE h.session_id=sid;
 -- The marker is available only after exact prefix verification in this
 -- serializable transaction. This route can append only the pinned intent.
 IF version=a.prior THEN RETURN true; END IF;
 RETURN (version=a.prior+2
    AND polygon_buy.closed_book_command_tail(sid,a.prior)) IS TRUE;
END $verify$;
RESET ROLE;

-- Compare every applicable historical reserve and settle snapshot with the
-- unchanged full ledger calculation. Cross-day transitions use the original.
DO $compare$
DECLARE r record; reconstructed jsonb; checked integer:=0;
BEGIN
 FOR r IN
  SELECT i.session_id sid,i.id iid,i.quota_day,i.admitted_at,i.version prior_plus_one,
         s.version,s.id,s.data,base.id base_id
  FROM live_buy_core.intents i JOIN live_buy_core.snapshots base
   ON (base.session_id,base.version)=(i.session_id,i.version-1)
  JOIN live_buy_core.snapshots s ON s.session_id=i.session_id AND
   (s.version=i.version OR EXISTS(SELECT FROM live_buy_core.executions e
     WHERE (e.session_id,e.intent_id,e.version)=(i.session_id,i.id,s.version) AND s.version=i.version+1))
 LOOP
  reconstructed:=live_buy_core.closed_snapshot_delta(r.sid,r.iid,r.version,r.id,
    live_buy_core.compute_state_at(r.sid,r.prior_plus_one-1,r.base_id,r.admitted_at),r.quota_day);
  IF reconstructed IS NOT NULL THEN
   IF reconstructed IS DISTINCT FROM r.data OR reconstructed IS DISTINCT FROM live_buy_core.compute_state_at(
    r.sid,r.version,r.id,live_buy_core.event_time(r.sid,r.version))
   THEN RAISE EXCEPTION 'Snapshot delta mismatch at version %',r.version; END IF;
   checked:=checked+1;
  END IF;
 END LOOP;
 IF checked<4 THEN RAISE EXCEPTION 'Too few historical snapshots exercised the fast path'; END IF;
 RAISE NOTICE 'Verified % historical snapshots against full accounting',checked;
END $compare$;

DO $revalidate$
DECLARE s uuid;
BEGIN
 PERFORM polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
 FOR s IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
  IF polygon_prefix_replay.refresh(s) IS DISTINCT FROM true
    OR live_buy_core.valid(s) IS DISTINCT FROM true OR polygon_buy.command_valid(s) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'Existing financial history did not revalidate'; END IF;
 END LOOP;
END $revalidate$;
\if :apply
COMMIT;
\else
ROLLBACK;
\endif
