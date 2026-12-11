-- Run shared admission predicates once on the paired quote issuer route.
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
 OR EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database() AND usename<>'postgres')
 THEN RAISE EXCEPTION 'Expected the isolated and idle ExchangeV3 issuer'; END IF;
END $scope$;

DO $compile$
DECLARE outer_issuer regprocedure:='polygon_prefix_replay.receipt_certified_issue(jsonb,uuid,text)';
        paired_issuer regprocedure:='polygon.pair_live_issue(jsonb,uuid)';
        original text; repeated text;
BEGIN
 -- The existing paired issuer still checks these conditions on the exact
 -- same session, source signal and normalized log before writing either row.
 IF (SELECT encode(sha256(convert_to(prosrc,'UTF8')),'hex') FROM pg_proc WHERE oid=paired_issuer)
    IS DISTINCT FROM '086cf636f10e6c042cdc21b5e1c34f1e54f16268839bc116bb2e87dbed805496'
 THEN RAISE EXCEPTION 'Unexpected paired issuer'; END IF;
 IF (SELECT encode(sha256(convert_to(prosrc,'UTF8')),'hex') FROM pg_proc WHERE oid=outer_issuer)
    IS DISTINCT FROM 'f404a8893fa0d5bc4e598940a6ac14743a73fb5192fce9d5c903c9e390aaeeb0'
 THEN RAISE EXCEPTION 'Unexpected certified issuer'; END IF;
 original:=pg_get_functiondef(outer_issuer);
 repeated:=$old$    OR demo_delivery.pair_live_canonical(target_sid,sig) IS DISTINCT FROM true
    OR demo_delivery.pair_live_window_admits(target_sid,sig) IS DISTINCT FROM true
    OR demo_delivery.pair_live_prior_blocks(target_sid,sig) IS DISTINCT FROM false
    OR demo_delivery.polygon_finance_block_allowed(target_sid,q->'normalizedLog') IS DISTINCT FROM true$old$;
 IF cardinality(string_to_array(original,repeated))<>2
 OR cardinality(string_to_array(original,$call$ IF route='paired' THEN answer:=polygon.pair_live_issue(q,lease);$call$))<>2
 THEN RAISE EXCEPTION 'Unexpected issuer dispatch or admission sequence'; END IF;
 EXECUTE replace(original,repeated,$new$    OR (route IS DISTINCT FROM 'paired' AND (
        demo_delivery.pair_live_canonical(target_sid,sig) IS DISTINCT FROM true
        OR demo_delivery.pair_live_window_admits(target_sid,sig) IS DISTINCT FROM true
        OR demo_delivery.pair_live_prior_blocks(target_sid,sig) IS DISTINCT FROM false
        OR demo_delivery.polygon_finance_block_allowed(target_sid,q->'normalizedLog') IS DISTINCT FROM true))$new$);
END $compile$;

DO $revalidate$
DECLARE s uuid;
BEGIN
 PERFORM polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
 FOR s IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
  IF polygon_prefix_replay.refresh(s) IS DISTINCT FROM true
    OR live_buy_core.valid(s) IS DISTINCT FROM true OR polygon_buy.command_valid(s) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'Closed issuer or history did not revalidate'; END IF;
 END LOOP;
END $revalidate$;
\if :apply
COMMIT;
\else
ROLLBACK;
\endif
