-- Reuse an already-proven account state for the exact same-day reserve.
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
DO $reserve$
DECLARE fn regprocedure:='live_buy_core.reserve(uuid,jsonb)'::regprocedure;
 definition text;
 needle constant text:=' st:=live_buy_core.compute_state_at(sid,h,(live_buy_core.read_state(sid)->>''snapshotId'')::uuid,t);';
BEGIN
 SELECT pg_get_functiondef(fn) INTO STRICT definition;
 IF (SELECT encode(sha256(convert_to(prosrc,'UTF8')),'hex') FROM pg_proc WHERE oid=fn)
       IS DISTINCT FROM '3999a207f82e67cf70d2859f19ddb3dd26b818cc24bcf1281a537961c511809c'
    OR cardinality(string_to_array(definition,needle))<>2
 THEN RAISE EXCEPTION 'Unexpected stock reserve calculation'; END IF;
 EXECUTE replace(definition,needle,$reuse$
 IF EXISTS(SELECT FROM live_buy_core.closed_book_history_attempt active
    WHERE (active.tx,active.sid,active.prior,active.intent_id,active.reserve_id)=
          (pg_current_xact_id_if_assigned(),reserve.sid,h,(req->>'intentId')::uuid,(req->>'commandId')::uuid))
   AND (live_buy_core.event_time(sid,h) AT TIME ZONE s.timezone_name)::date=day
 THEN
   st:=live_buy_core.read_state(sid);
 ELSE
   st:=live_buy_core.compute_state_at(sid,h,(live_buy_core.read_state(sid)->>'snapshotId')::uuid,t);
 END IF;$reuse$);
END $reserve$;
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
