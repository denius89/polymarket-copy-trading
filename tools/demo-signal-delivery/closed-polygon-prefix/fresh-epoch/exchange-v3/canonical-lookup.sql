-- Keep exact canonical membership and bound the block access to its full key.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='55s';

DO $install$
DECLARE
 target regprocedure := 'demo_delivery.pair_live_canonical(uuid,bigint)'::regprocedure;
 definition text;
 source text;
 old_join constant text := $old$
 JOIN demo_delivery.fresh_polygon_blocks f ON (f.wallet,f.run_id,f.height)=(a.owner_address,CASE WHEN polygon_prefix_replay.fresh_epoch_has_signal(sig) THEN polygon_prefix_replay.fresh_epoch_canonical_run(sid,sig) ELSE a.run_id END,(s.payload#>>'{header,number}')::bigint)$old$;
 new_join constant text := $new$
 JOIN LATERAL (
   SELECT b.block_hash,b.parent_hash,b.events
   FROM demo_delivery.fresh_polygon_blocks b
   WHERE (b.wallet,b.run_id,b.height)=(a.owner_address,CASE WHEN polygon_prefix_replay.fresh_epoch_has_signal(sig) THEN polygon_prefix_replay.fresh_epoch_canonical_run(sid,sig) ELSE a.run_id END,(s.payload#>>'{header,number}')::bigint)
   OFFSET 0
 ) f ON true$new$;
BEGIN
 IF session_user<>'postgres'
  OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
  OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_window)
  OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
  OR (SELECT count(*) FROM polygon_prefix_replay.sessions x
        WHERE x.certificate=polygon_prefix_replay.current_stamp(x.sid))<>2
 THEN RAISE EXCEPTION 'Expected the sealed two-session validation database'; END IF;

 SELECT prosrc INTO STRICT source FROM pg_proc WHERE oid=target AND proowner='postgres'::regrole AND prosecdef;
 IF encode(sha256(convert_to(source,'UTF8')),'hex')<>'425c25d9d2fa29a8831dfdb04115c5199f143c4e1f8a8fa4175cba9fffa3201d'
    OR cardinality(string_to_array(source,old_join))<>2
 THEN RAISE EXCEPTION 'Unexpected canonical membership definition'; END IF;
 definition:=pg_get_functiondef(target);
 EXECUTE replace(definition,source,replace(source,old_join,new_join));
END $install$;

\if :apply
DO $revalidate$
DECLARE s uuid;
BEGIN
 PERFORM polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
 FOR s IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
  IF polygon_prefix_replay.refresh(s) IS DISTINCT FROM true THEN RAISE EXCEPTION 'Archive certificate refresh failed'; END IF;
 END LOOP;
END $revalidate$;
COMMIT;
\else
ROLLBACK;
\endif
