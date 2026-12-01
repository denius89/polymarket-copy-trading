-- A planner comparison only on a fresh isolated local financial-core fixture.
-- Keep the same query text, relationships, time, limits, and deferred triggers.
BEGIN;
SET LOCAL search_path = pg_catalog;
DO $install$
DECLARE
    fn regprocedure := 'live_buy_core.compute_state_at(uuid,bigint,uuid,timestamptz)'::regprocedure;
    original text;
    definition text;
BEGIN
    IF current_database() !~ '^(postgres|pm_portfolio_([0-9]|1[0-5]))$' OR inet_server_addr() IS NOT NULL
        OR current_setting('listen_addresses') <> '' OR current_setting('data_directory') NOT LIKE '%/cct-pm-portfolios-%/pg'
        OR EXISTS(SELECT FROM live_buy_core.scopes) OR to_regnamespace('polygon_buy') IS NOT NULL
    THEN RAISE EXCEPTION 'Expected an empty private financial workload database'; END IF;
    SELECT p.prosrc, pg_get_functiondef(p.oid) INTO STRICT original, definition
        FROM pg_proc p JOIN pg_language l ON p.prolang=l.oid WHERE p.oid=fn AND l.lanname='sql';
    IF encode(sha256(convert_to(original,'UTF8')),'hex') <> '1ae2a2292ade7c211aa88345d540670c81ccda96f8ba7d750ada3c4b2a22d06d'
    THEN RAISE EXCEPTION 'Unexpected state calculation source'; END IF;
    EXECUTE replace(definition,'FUNCTION live_buy_core.compute_state_at(', 'FUNCTION live_buy_core.portfolio_stock_state_at(');
    EXECUTE format('CREATE OR REPLACE FUNCTION live_buy_core.compute_state_at(sid uuid,v bigint,snapshot_id uuid,at_time timestamptz)
        RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog SET plan_cache_mode=force_generic_plan AS %L',
        'BEGIN RETURN (' || original || '); END');
END
$install$;
REVOKE ALL ON FUNCTION live_buy_core.portfolio_stock_state_at(uuid,bigint,uuid,timestamptz) FROM PUBLIC;
COMMIT;
