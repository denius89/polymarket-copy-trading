-- Reuse the stock financial calculation plan inside each book-bound writer.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='55s';

DO $install$
DECLARE
 target regprocedure := 'live_buy_core.compute_state_at(uuid,bigint,uuid,timestamptz)'::regprocedure;
 definition text;
 source text;
 expected record;
 validated integer:=0;
BEGIN
 IF session_user<>'postgres'
  OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
  OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_window)
  OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
  OR (SELECT count(*) FROM polygon_prefix_replay.sessions x
        WHERE x.certificate=polygon_prefix_replay.current_stamp(x.sid))<>2
 THEN RAISE EXCEPTION 'Expected the sealed two-session validation database'; END IF;

 SELECT p.prosrc,pg_get_functiondef(p.oid) INTO STRICT source,definition
 FROM pg_proc p JOIN pg_language l ON l.oid=p.prolang WHERE p.oid=target AND l.lanname='sql';
 IF encode(sha256(convert_to(source,'UTF8')),'hex')<>'1ae2a2292ade7c211aa88345d540670c81ccda96f8ba7d750ada3c4b2a22d06d'
 THEN RAISE EXCEPTION 'Unexpected stock financial calculation'; END IF;

 EXECUTE format('CREATE OR REPLACE FUNCTION live_buy_core.compute_state_at(sid uuid,v bigint,snapshot_id uuid,at_time timestamptz)
  RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog SET plan_cache_mode=force_generic_plan AS %L',
  'BEGIN RETURN ('||source||'); END');
 FOR expected IN SELECT snap.* FROM live_buy_core.snapshots snap
                 JOIN polygon_prefix_replay.sessions x ON x.sid=snap.session_id LOOP
  IF live_buy_core.compute_state(expected.session_id,expected.version,expected.id) IS DISTINCT FROM expected.data
  THEN RAISE EXCEPTION 'Planned calculation differs from saved snapshot'; END IF;
  validated:=validated+1;
 END LOOP;
 IF validated<2 THEN RAISE EXCEPTION 'Expected both account histories'; END IF;
END $install$;

\if :apply
DO $revalidate$
DECLARE s uuid;
BEGIN
 PERFORM polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
 FOR s IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
  IF polygon_prefix_replay.refresh(s) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'Archive certificate refresh failed'; END IF;
 END LOOP;
END $revalidate$;
COMMIT;
\else
ROLLBACK;
\endif
