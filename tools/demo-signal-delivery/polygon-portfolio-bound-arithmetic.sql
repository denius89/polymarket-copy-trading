-- Two single-expression SQL calls previously resolved at every invocation.
-- Bind exactly the same expressions under pg_catalog at installation. Their
-- function and operator OIDs are stored in the SQL-standard parsed body.
BEGIN;
SET LOCAL search_path=pg_catalog;
DO $install$
DECLARE
    f regprocedure;
    fn text;
    src text;
    ddl text;
    returns_type regtype;
    saved_hash text;
BEGIN
    IF inet_server_addr() IS NOT NULL OR current_setting('listen_addresses')<>''
        OR current_setting('data_directory') NOT LIKE '%/cct-pm-portfolios-%/pg'
        OR current_database() !~ '^(postgres|pm_portfolio_([0-9]|1[0-5]))$'
        OR EXISTS(SELECT FROM live_buy_core.scopes) OR to_regnamespace('polygon_buy') IS NOT NULL
        OR to_regprocedure('live_buy_core.portfolio_stock_q(numeric,numeric)') IS NULL
    THEN RAISE EXCEPTION 'Expected an empty private rational workload'; END IF;
    FOR fn,saved_hash IN VALUES
        ('addq','1b1b11754d6246bf90b357360e6c177aef1732eb56e286910871f77aa1cf2907'),
        ('cmp','57a0bfd452a02a9c57d6670dcde3c77276e59127b4bbf10acb497b34abcd778f') LOOP
        f:=format('live_buy_core.%I(jsonb,jsonb)',fn)::regprocedure;
        SELECT pg_get_functiondef(p.oid), p.prosrc, p.prorettype INTO STRICT ddl,src,returns_type FROM pg_proc p
            WHERE p.oid=f AND p.provolatile='i' AND NOT p.prosecdef;
        IF encode(sha256(convert_to(src,'UTF8')),'hex') <> saved_hash THEN RAISE EXCEPTION 'Unknown %',fn; END IF;
        ddl:=replace(ddl,'FUNCTION live_buy_core.'||fn||'(', 'FUNCTION live_buy_core.portfolio_stock_'||fn||'(');
        EXECUTE replace(ddl,'SELECT live_buy_core.q(', 'SELECT live_buy_core.portfolio_stock_q(');
        EXECUTE format('CREATE OR REPLACE FUNCTION live_buy_core.%I(a jsonb,b jsonb) RETURNS %s LANGUAGE sql IMMUTABLE RETURN %s',
            fn,returns_type,regexp_replace(src,'^[[:space:]]*SELECT[[:space:]]+',''));
        IF NOT EXISTS(SELECT FROM pg_proc WHERE oid=f AND prosqlbody IS NOT NULL AND proconfig IS NULL) THEN
            RAISE EXCEPTION 'Bound expression missing'; END IF;
    END LOOP;
    IF EXISTS (WITH values AS (SELECT live_buy_core.portfolio_stock_q(n,d) AS v FROM generate_series(-8,8) n CROSS JOIN generate_series(1,8) d),
        pairs AS (SELECT a.v a,b.v b FROM values a CROSS JOIN values b)
        SELECT FROM pairs WHERE live_buy_core.addq(a,b) IS DISTINCT FROM live_buy_core.portfolio_stock_addq(a,b)
          OR live_buy_core.cmp(a,b) IS DISTINCT FROM live_buy_core.portfolio_stock_cmp(a,b))
    THEN RAISE EXCEPTION 'Exact arithmetic difference'; END IF;
END $install$;
REVOKE ALL ON FUNCTION live_buy_core.portfolio_stock_addq(jsonb,jsonb),live_buy_core.portfolio_stock_cmp(jsonb,jsonb) FROM PUBLIC;
COMMIT;
