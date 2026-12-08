-- Read the same ten verified events from the immutable, indexed epoch journal.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='55s';

DO $install$
DECLARE
 target regprocedure := 'polygon_prefix_replay.fresh_epoch_window_admits(uuid,bigint)'::regprocedure;
 definition text;
 source text;
 original text;
 replacement text;
 start_scan constant text := 'CROSS JOIN LATERAL (';
 end_scan constant text := ') first_ten';
 old_table constant text := 'FROM demo_delivery.fresh_polygon_blocks f CROSS JOIN LATERAL jsonb_array_elements(f.events) ev(item)';

BEGIN
 IF session_user<>'postgres'
  OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
  OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_window)
  OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
  OR (SELECT count(*) FROM polygon_prefix_replay.sessions x
        WHERE x.certificate=polygon_prefix_replay.current_stamp(x.sid))<>2
 THEN RAISE EXCEPTION 'Expected the sealed two-session validation database'; END IF;

 SELECT prosrc INTO STRICT source FROM pg_proc WHERE oid=target AND proowner='postgres'::regrole AND prosecdef;
 IF encode(sha256(convert_to(source,'UTF8')),'hex')<>'40ef3a072d857b9b55c43189579d194bbf32f5ec1a995b7be2170f0e77f4d0cf'
    OR cardinality(string_to_array(source,start_scan))<>2
    OR cardinality(string_to_array(source,end_scan))<>2
 THEN RAISE EXCEPTION 'Unexpected certified epoch window definition'; END IF;
 original:=split_part(split_part(source,start_scan,2),end_scan,1);
 IF cardinality(string_to_array(original,old_table))<>2
 THEN RAISE EXCEPTION 'Unexpected canonical epoch scan'; END IF;
 replacement:=replace(original,old_table,'FROM polygon_prefix_replay.fresh_epoch_signals x');
 replacement:=replace(replacement,'ev.item->>''executionKey''','x.execution_key');
 replacement:=replace(replacement,'ev.item->''payload''','x.source_payload');
 replacement:=replace(replacement,'ev.item#>>''{payload,','x.source_payload#>>''{');
 replacement:=replace(replacement,'(f.wallet,f.run_id)=(e.wallet,e.source_run)',
                     'x.epoch_id=e.id AND (x.wallet,x.source_run)=(e.wallet,e.source_run)');
 replacement:=replace(replacement,'f.height','x.height');
 IF position('ev.item' IN replacement)<>0 OR position('f.' IN replacement)<>0
    OR position('ORDER BY x.height' IN replacement)=0
 THEN RAISE EXCEPTION 'Unexpected remaining block scan dependencies'; END IF;
 IF EXISTS (
   WITH original AS MATERIALIZED (
     SELECT e.id epoch_id,e.wallet,e.source_run,f.height,ev.item->>'executionKey' execution_key,ev.item->'payload' payload
     FROM polygon_prefix_replay.fresh_source_epochs e
     JOIN demo_delivery.fresh_polygon_blocks f ON (f.wallet,f.run_id)=(e.wallet,e.source_run)
     CROSS JOIN LATERAL jsonb_array_elements(f.events) ev(item)
   ), indexed AS MATERIALIZED (
     SELECT x.epoch_id,x.wallet,x.source_run,x.height,x.execution_key,x.source_payload
     FROM polygon_prefix_replay.fresh_epoch_signals x
   )
   SELECT FROM ((TABLE original EXCEPT ALL TABLE indexed) UNION ALL
                (TABLE indexed EXCEPT ALL TABLE original)) differences
 ) THEN RAISE EXCEPTION 'Verified block events differ from the epoch index'; END IF;

  CREATE INDEX v3_epoch_buy_order ON polygon_prefix_replay.fresh_epoch_signals
   (epoch_id,height,((source_payload#>>'{log,logIndex}')::numeric));
 definition:=pg_get_functiondef(target);
 EXECUTE replace(definition,source,replace(source,original,replacement));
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
