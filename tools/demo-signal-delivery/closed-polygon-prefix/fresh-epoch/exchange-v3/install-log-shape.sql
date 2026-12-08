-- Add ExchangeV3 to the sealed pair's normalised log reader.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='55s';

DO $install$
DECLARE
 shape regprocedure := 'polygon_live_activity.log_shape(jsonb)'::regprocedure;
 semantics regprocedure := 'polygon_live_activity.semantic(jsonb,jsonb)'::regprocedure;
 old_exchange constant text := '0xe2222d279d744050d28e00520010520000310f59';
 new_exchange constant text := '0xe3333700ca9d93003f00f0f71f8515005f6c00aa';
 def text;
 source text;
 old_shape constant text := 'fce9dedf3a7fe180ecb439a5b4dc51f2fbefc403a4b7b0bc18bca0f824508635';
 old_semantics constant text := 'f31b29f8548994857551f8e4bb06881d10e4a3520a89032185b1aed905411312';
BEGIN
 IF session_user<>'postgres'
  OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
  OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_window)
  OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
  OR (SELECT count(*) FROM polygon_prefix_replay.sessions x
        WHERE x.certificate=polygon_prefix_replay.current_stamp(x.sid))<>2
 THEN RAISE EXCEPTION 'Expected the sealed two-session validation database'; END IF;

 SELECT prosrc INTO STRICT source FROM pg_proc WHERE oid=shape;
 IF encode(sha256(convert_to(source,'UTF8')),'hex')<>old_shape
 THEN RAISE EXCEPTION 'Unexpected log validator'; END IF;
 SELECT prosrc INTO STRICT source FROM pg_proc WHERE oid=semantics;
 IF encode(sha256(convert_to(source,'UTF8')),'hex')<>old_semantics
 THEN RAISE EXCEPTION 'Unexpected semantic hash definition'; END IF;

 def:=pg_get_functiondef(shape);
 EXECUTE replace(def,format('v->>''exchange''=%L',old_exchange),
                     format('v->>''exchange'' IN (%L,%L)',old_exchange,new_exchange));
 def:=pg_get_functiondef(semantics);
 EXECUTE replace(def,format('v->>''exchange'' IS DISTINCT FROM %L',old_exchange),
                     format('coalesce(v->>''exchange'' IN (%L,%L),false) IS NOT TRUE',old_exchange,new_exchange));
 IF (SELECT position(new_exchange IN prosrc) FROM pg_proc WHERE oid=shape)=0
  OR (SELECT position(new_exchange IN prosrc) FROM pg_proc WHERE oid=semantics)=0
 THEN RAISE EXCEPTION 'Expected the new exchange in both validators'; END IF;
END $install$;
\if :apply
SELECT polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
DO $revalidate$
DECLARE s uuid;
BEGIN
 FOR s IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
  IF polygon_prefix_replay.refresh(s) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'Archive certificate refresh failed'; END IF;
 END LOOP;
END $revalidate$;
COMMIT;
\else
ROLLBACK;
\endif
