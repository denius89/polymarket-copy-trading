\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='30s';
SELECT set_config('polygon_pair_activity.expected_system', :'dedicated_system_id', true) AS bound_system \gset
DO $guard$
BEGIN
 IF session_user<>'postgres' OR current_user<>'postgres'
   OR polygon_prefix_replay.dedicated_scope_valid(current_setting('polygon_pair_activity.expected_system')) IS DISTINCT FROM true
   OR NOT EXISTS(SELECT FROM polygon_prefix_replay.fresh_epoch_installation
      WHERE singleton AND cluster_id=current_setting('polygon_pair_activity.expected_system'))
   OR to_regprocedure('polygon.recent_confirmed_buys_v1(jsonb)') IS NULL
   OR NOT EXISTS (SELECT FROM pg_trigger t
      WHERE t.tgrelid=to_regclass('polygon_prefix_replay.dedicated_closed_pin_receipts')
        AND t.tgname='immutable_closed_pin_receipts' AND t.tgenabled='A'
        AND t.tgfoid=to_regprocedure('polygon_prefix_replay.dedicated_keep_signal()'))
   OR (SELECT array_agg(id ORDER BY id) FROM polygon.paper_sessions) IS DISTINCT FROM
      ARRAY['2d3c94e5-31f0-42fb-a93e-0b822f602cc1'::uuid,'a43fb6ea-3855-4dc2-a43e-dfabad9887f1'::uuid]
   OR (SELECT count(DISTINCT user_id) FROM polygon.paper_sessions)<>2
   OR EXISTS(SELECT FROM pg_roles WHERE rolname='polygon_pair_activity_reader')
 THEN RAISE EXCEPTION 'Fresh dedicated owner bridge guard failed' USING ERRCODE='42501'; END IF;
END $guard$;
CREATE ROLE polygon_pair_activity_reader NOLOGIN NOINHERIT NOSUPERUSER
 NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD NULL;
ALTER ROLE polygon_pair_activity_reader IN DATABASE shadow_v00 SET default_transaction_read_only=on;
ALTER ROLE polygon_pair_activity_reader IN DATABASE shadow_v00 SET search_path=pg_catalog;
CREATE SCHEMA polygon_pair_activity AUTHORIZATION postgres;
REVOKE ALL ON SCHEMA polygon_pair_activity FROM PUBLIC;
CREATE FUNCTION polygon_pair_activity.read_confirmed(owner_id uuid, sid uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $read$
