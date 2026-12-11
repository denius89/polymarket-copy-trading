-- Prepare the reserve state for the current quota day, even for an old head.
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
DELETE FROM live_buy_core.closed_book_history_seal;
ALTER TABLE live_buy_core.closed_book_history_seal
 ADD COLUMN reserve_day date NOT NULL, ADD COLUMN reserve_state jsonb NOT NULL;

DO $compile$
DECLARE definition text; needle text; ending text; start_at integer; end_at integer;
BEGIN
 IF EXISTS(SELECT FROM (VALUES
   ('live_buy_core.compute_state_at(uuid,bigint,uuid,timestamptz)'::regprocedure,'7f94afca7d4a9ae0b096db9f707b006a999ecf17a5f8bc37110a0d2072423020'),
   ('live_buy_core.reserve(uuid,jsonb)'::regprocedure,'544eed8b7abb5d7c85c309f0b14271af1ac55eec3103e1ecd23520edf34e4d96')
 ) bound(oid,expected) JOIN pg_proc f ON f.oid=bound.oid
 WHERE encode(sha256(convert_to(f.prosrc,'UTF8')),'hex') IS DISTINCT FROM bound.expected)
 THEN RAISE EXCEPTION 'Unexpected state calculation or reserve routine'; END IF;
 definition:=pg_get_functiondef('live_buy_core.closed_book_seal(uuid,bigint,uuid,bigint)'::regprocedure);
 needle:='DECLARE version bigint; snapshot_id uuid; environment jsonb;';
 IF cardinality(string_to_array(definition,needle))<>2
 THEN RAISE EXCEPTION 'Unexpected portfolio proof declaration'; END IF;
 definition:=replace(definition,needle,needle||' prepared_at timestamptz; prepared_day date; prepared_state jsonb;');
 needle:=' INSERT INTO live_buy_core.closed_book_history_seal VALUES';
 IF cardinality(string_to_array(definition,needle))<>2
 THEN RAISE EXCEPTION 'Unexpected portfolio proof write'; END IF;
 definition:=replace(definition,needle,$prepare$
 prepared_at:=clock_timestamp();
 SELECT (prepared_at AT TIME ZONE s.timezone_name)::date INTO STRICT prepared_day
 FROM live_buy_core.scopes s WHERE s.session_id=sid;
 prepared_state:=live_buy_core.compute_state_at(sid,version,snapshot_id,prepared_at);
 IF prepared_state IS NULL THEN RAISE EXCEPTION 'Missing current-day reserve state' USING ERRCODE='40001'; END IF;
$prepare$||needle);
 needle:='environment,live_buy_core.closed_book_command_hash(sid,NULL,NULL))';
 IF cardinality(string_to_array(definition,needle))<>2
 THEN RAISE EXCEPTION 'Unexpected portfolio history fields'; END IF;
 definition:=replace(definition,needle,'environment,live_buy_core.closed_book_command_hash(sid,NULL,NULL),prepared_day,prepared_state)');
 needle:='commands=EXCLUDED.commands;';
 IF cardinality(string_to_array(definition,needle))<>2
 THEN RAISE EXCEPTION 'Unexpected portfolio refresh'; END IF;
 EXECUTE replace(definition,needle,'commands=EXCLUDED.commands,reserve_day=EXCLUDED.reserve_day,reserve_state=EXCLUDED.reserve_state;');

 definition:=pg_get_functiondef('live_buy_core.reserve(uuid,jsonb)'::regprocedure);
 needle:=' IF EXISTS(SELECT FROM live_buy_core.closed_book_history_attempt active';
 ending:=' END IF;';
 IF cardinality(string_to_array(definition,needle))<>2
 THEN RAISE EXCEPTION 'Unexpected same-day reserve branch'; END IF;
 start_at:=strpos(definition,needle);
 end_at:=start_at-1+strpos(substr(definition,start_at),ending)+length(ending);
 IF strpos(substr(definition,start_at,end_at-start_at),'st:=live_buy_core.read_state(sid);')=0
 THEN RAISE EXCEPTION 'Previous reserve fallback changed'; END IF;
 EXECUTE substr(definition,1,start_at-1)||$reuse$
 SELECT seal.reserve_state INTO st
 FROM live_buy_core.closed_book_history_attempt active JOIN live_buy_core.closed_book_history_seal seal
   ON (seal.sid,seal.version,seal.history)=(active.sid,active.prior,active.history)
 WHERE (active.tx,active.sid,active.prior,active.intent_id,active.reserve_id)=
          (pg_current_xact_id_if_assigned(),reserve.sid,h,(req->>'intentId')::uuid,(req->>'commandId')::uuid)
   AND seal.reserve_day=day;
 IF st IS NULL THEN
   st:=live_buy_core.compute_state_at(sid,h,(live_buy_core.read_state(sid)->>'snapshotId')::uuid,t);
 END IF;$reuse$||substr(definition,end_at);
END $compile$;
RESET ROLE;

\if :apply
DO $revalidate$
DECLARE s uuid;
BEGIN
 PERFORM polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
 FOR s IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
  IF polygon_prefix_replay.refresh(s) IS DISTINCT FROM true OR live_buy_core.valid(s) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'Unchanged history did not revalidate'; END IF;
 END LOOP;
END $revalidate$;
COMMIT;
\else
ROLLBACK;
\endif
