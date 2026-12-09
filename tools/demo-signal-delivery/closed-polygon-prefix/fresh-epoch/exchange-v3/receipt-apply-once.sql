-- Remove repeated source predicates from the sealed ExchangeV3 apply path.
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
 OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_pin)
 OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
 OR EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database() AND usename<>'postgres')
 THEN RAISE EXCEPTION 'Expected the isolated and idle ExchangeV3 writer'; END IF;
END $scope$;

DO $compile$
DECLARE outer_apply regprocedure:='demo_delivery.pair_live_certified_apply(uuid,text,bigint,uuid)';
        inner_apply regprocedure:='polygon_buy.pair_live_checked_apply(uuid,text,bigint)';
        outer_definition text; after_text text; patch record;
BEGIN
 IF EXISTS(SELECT FROM (VALUES
   (outer_apply,'abc8b3ca6fd01b51471373ba5c46345f736a3eecda2ec90ddf7d1f2832ebb750'),
   (inner_apply,'00c09033a20193fe4b984694cb62295fae97b78632bf447cc9d9a4b5d5525aeb'),
   ('demo_delivery.pair_live_canonical(uuid,bigint)'::regprocedure,'271e43551ac9f114d90a6f7cafedbd6c64d7abfb28bf7d91ebda85e11e499934'),
   ('demo_delivery.pair_live_prior_blocks(uuid,bigint)'::regprocedure,'16b8d2beb4febdb2c7716977724ce340dc0982ff349ff222526492721bc0c2ad'),
   ('demo_delivery.polygon_finance_block_allowed(uuid,jsonb)'::regprocedure,'84df81d72db54d721df7b7224726aca47a943316b3d40a27b7f1eda9aeb36ca0'),
   ('demo_delivery.pair_live_command_source_ok(uuid,uuid,bigint,uuid)'::regprocedure,'31fac17f5120a81aadcbe84ba99d0dcc32a1ad91bc6a25571f4d7a5c34457dc2')
 ) pinned(oid,expected) JOIN pg_proc f ON f.oid=pinned.oid
 WHERE encode(sha256(convert_to(f.prosrc,'UTF8')),'hex') IS DISTINCT FROM pinned.expected)
 OR to_regprocedure('polygon_buy.pair_live_checked_apply_certified_once(uuid,text,bigint)') IS NOT NULL
 OR NOT EXISTS(SELECT FROM pg_proc f WHERE f.oid=inner_apply AND f.prosecdef
   AND f.proowner='polygon_owner'::regrole AND f.proacl=ARRAY['polygon_owner=X/polygon_owner'::aclitem])
 THEN RAISE EXCEPTION 'Unexpected certified apply path or inner role'; END IF;

 after_text:=pg_get_functiondef(outer_apply);
 FOR patch IN SELECT * FROM (VALUES
   ($outer_scope_before$ IF checked IS NULL OR demo_delivery.pair_live_canonical(sid,sig) IS DISTINCT FROM true$outer_scope_before$,
    $outer_scope_after$ IF checked IS NULL$outer_scope_after$),
   ($outer_gate_before$ IF demo_delivery.pair_live_window_admits(sid,sig) IS NOT TRUE OR demo_delivery.polygon_finance_block_allowed(sid,src.raw_log) IS NOT TRUE
 OR deadline<=clock_timestamp() OR (quote->>'expectedVersion') IS DISTINCT FROM checked->>'version'
 OR demo_delivery.pair_live_prior_blocks(sid,sig) THEN RAISE EXCEPTION 'Prior state changed or expired' USING ERRCODE='40001'; END IF;$outer_gate_before$,
    $outer_gate_after$ IF demo_delivery.pair_live_window_admits(sid,sig) IS NOT TRUE
 OR deadline<=clock_timestamp() OR (quote->>'expectedVersion') IS DISTINCT FROM checked->>'version'
 THEN RAISE EXCEPTION 'Prior state changed or expired' USING ERRCODE='40001'; END IF;$outer_gate_after$),
   ($outer_call_before$reply:=polygon_buy.pair_live_checked_apply(sid,eid,sig);$outer_call_before$,
    $outer_call_after$reply:=polygon_buy.pair_live_checked_apply_certified_once(sid,eid,sig);$outer_call_after$)
 ) edits(needle,replacement)
 LOOP
  IF cardinality(string_to_array(after_text,patch.needle))<>2
  THEN RAISE EXCEPTION 'Unexpected outer apply predicate'; END IF;
  after_text:=replace(after_text,patch.needle,patch.replacement);
 END LOOP;
 outer_definition:=after_text;

 -- Leave the existing inner function available to the legacy caller with its
 -- original SQLSTATEs. Derive a private copy bound to the exact same body.
 after_text:=pg_get_functiondef(inner_apply);
 FOR patch IN SELECT * FROM (VALUES
   ($inner_name_before$FUNCTION polygon_buy.pair_live_checked_apply(sid uuid, eid text, sig bigint)$inner_name_before$,
    $inner_name_after$FUNCTION polygon_buy.pair_live_checked_apply_certified_once(sid uuid, eid text, sig bigint)$inner_name_after$),
   ($inner_block_before$ IF NOT demo_delivery.polygon_finance_block_allowed(sid,q->'normalizedLog')
 THEN RAISE EXCEPTION 'Polygon fill outside fresh financial coverage' USING ERRCODE='42501'; END IF;$inner_block_before$,
    $inner_block_after$ IF demo_delivery.polygon_finance_block_allowed(sid,q->'normalizedLog') IS NOT TRUE
 THEN RAISE EXCEPTION 'Prior state changed or expired' USING ERRCODE='40001'; END IF;$inner_block_after$),
   ($inner_gate_before$ IF demo_delivery.pair_live_command_source_ok(sid,(q->>'observationId')::uuid,sig,ad.id) IS NOT TRUE
    OR demo_delivery.pair_live_prior_blocks(sid,sig) OR clock_timestamp()>=ad.expires_at
 THEN RAISE EXCEPTION 'Canonical personal admission unavailable'; END IF;$inner_gate_before$,
    $inner_gate_after$ IF demo_delivery.pair_live_prior_blocks(sid,sig)
 THEN RAISE EXCEPTION 'Prior state changed or expired' USING ERRCODE='40001'; END IF;
 IF demo_delivery.pair_live_command_source_ok(sid,(q->>'observationId')::uuid,sig,ad.id) IS NOT TRUE THEN
   -- The composed source check includes the canonical read. Check it again
   -- solely on refusal to preserve the original recoverable SQLSTATE.
   IF demo_delivery.pair_live_canonical(sid,sig) IS DISTINCT FROM true
   THEN RAISE EXCEPTION 'Inactive financial scope' USING ERRCODE='40001'; END IF;
   RAISE EXCEPTION 'Canonical personal admission unavailable';
 END IF;
 IF clock_timestamp()>=ad.expires_at
 THEN RAISE EXCEPTION 'Canonical personal admission unavailable'; END IF;$inner_gate_after$)
 ) edits(needle,replacement)
 LOOP
  IF cardinality(string_to_array(after_text,patch.needle))<>2
  THEN RAISE EXCEPTION 'Unexpected inner apply predicate'; END IF;
  after_text:=replace(after_text,patch.needle,patch.replacement);
 END LOOP;
 EXECUTE after_text;
 ALTER FUNCTION polygon_buy.pair_live_checked_apply_certified_once(uuid,text,bigint) OWNER TO polygon_owner;
 REVOKE ALL ON FUNCTION polygon_buy.pair_live_checked_apply_certified_once(uuid,text,bigint) FROM PUBLIC,polygon_executor;
 IF EXISTS(SELECT
    FROM pg_proc f CROSS JOIN LATERAL aclexplode(coalesce(f.proacl,acldefault('f',f.proowner))) a
    WHERE f.oid='polygon_buy.pair_live_checked_apply_certified_once(uuid,text,bigint)'::regprocedure
      AND a.grantee<>f.proowner)
 THEN RAISE EXCEPTION 'Unexpected certified inner apply access'; END IF;
 EXECUTE outer_definition;
END $compile$;

DO $revalidate$
DECLARE s uuid;
BEGIN
 PERFORM polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
 FOR s IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
  IF polygon_prefix_replay.refresh(s) IS DISTINCT FROM true
    OR live_buy_core.valid(s) IS DISTINCT FROM true OR polygon_buy.command_valid(s) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'Closed apply history did not revalidate'; END IF;
 END LOOP;
END $revalidate$;
\if :apply
COMMIT;
\else
ROLLBACK;
\endif
