-- On the dedicated closed Polymarket database, use PostgreSQL's exact GCD for
-- normalization and for checking the canonical form of rational JSON values.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='65s';
DO $install$
DECLARE
    f regprocedure;
    fn text;
    definition text;
    original text;
BEGIN
    IF session_user<>'postgres' OR inet_server_addr() IS NOT NULL
       OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
       OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_window)
       OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
       OR to_regprocedure('live_buy_core.closed_snapshot_delta(uuid,uuid,bigint,uuid,jsonb,date)') IS NULL
    THEN RAISE EXCEPTION 'Expected the isolated ExchangeV3 accounting database'; END IF;
    FOREACH fn IN ARRAY ARRAY['q','valid_q'] LOOP
        f:=CASE fn WHEN 'q' THEN 'live_buy_core.q(numeric,numeric)'::regprocedure
                   ELSE 'live_buy_core.valid_q(jsonb)'::regprocedure END;
        SELECT pg_get_functiondef(p.oid), p.prosrc INTO STRICT definition,original FROM pg_proc p WHERE oid=f;
        IF encode(sha256(convert_to(original,'UTF8')),'hex') <> (CASE fn WHEN 'q' THEN
            '2f1cd8ee417bc8075957b3f511423f2fe7a76493d2459fa0e472379e3d7d8023' ELSE
            '5255be2ce523ea185b40f416390fdca77e19a21c45a2d449e3d7a07e07d9c371' END)
        THEN RAISE EXCEPTION 'Unexpected definition of %',fn; END IF;
        definition:=replace(definition,'FUNCTION live_buy_core.'||fn||'(', 'FUNCTION live_buy_core.portfolio_stock_'||fn||'(');
        IF fn='valid_q' THEN definition:=replace(definition,'=live_buy_core.q(', '=live_buy_core.portfolio_stock_q('); END IF;
        EXECUTE definition;
        EXECUTE format('ALTER FUNCTION live_buy_core.portfolio_stock_%s OWNER TO polygon_owner',
            CASE fn WHEN 'q' THEN 'q(numeric,numeric)' ELSE 'valid_q(jsonb)' END);
    END LOOP;
    -- All checks on argument domains, sign, resource limits and normalization
    -- still run in the stock function body. Replace only the Euclidean loop.
    SELECT pg_get_functiondef('live_buy_core.q(numeric,numeric)'::regprocedure) INTO definition;
    EXECUTE replace(definition,'a:=abs(n);b:=d; WHILE b<>0 LOOP r:=mod(a,b);a:=b;b:=r;END LOOP;',
                               'a:=pg_catalog.gcd(n,d);');
END
$install$;

CREATE OR REPLACE FUNCTION live_buy_core.valid_q(v jsonb) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE SET search_path=pg_catalog AS $$
DECLARE n text:=v->>'n'; d text:=v->>'d';
BEGIN
    IF jsonb_typeof(v->'n') IS DISTINCT FROM 'string' OR jsonb_typeof(v->'d') IS DISTINCT FROM 'string'
        OR (n ~ '^(0|-?[1-9][0-9]{0,255})$') IS DISTINCT FROM true
        OR (d ~ '^[1-9][0-9]{0,255}$') IS DISTINCT FROM true
    THEN RETURN false; END IF;
    RETURN v=jsonb_build_object('n',n,'d',d) AND pg_catalog.gcd(n::numeric,d::numeric)=1;
END $$;
REVOKE ALL ON FUNCTION live_buy_core.portfolio_stock_q(numeric,numeric),live_buy_core.portfolio_stock_valid_q(jsonb) FROM PUBLIC;

DO $compare$
DECLARE input_n numeric; input_d numeric; old_result jsonb; new_result jsonb; old_error text; new_error text;
BEGIN
    FOR input_n,input_d IN SELECT a,b FROM unnest(ARRAY[NULL,'NaN','Infinity','-Infinity',-3.5,0,1,1.000,10^256::numeric,10^258::numeric]::numeric[]) a
      CROSS JOIN unnest(ARRAY[NULL,-15,-1,0,1,1.000,2,2.1,10^257::numeric]::numeric[]) b LOOP
        old_result:=NULL; new_result:=NULL; old_error:=NULL; new_error:=NULL;
        BEGIN old_result:=live_buy_core.portfolio_stock_q(input_n,input_d); EXCEPTION WHEN OTHERS THEN old_error:=SQLSTATE; END;
        BEGIN new_result:=live_buy_core.q(input_n,input_d); EXCEPTION WHEN OTHERS THEN new_error:=SQLSTATE; END;
        IF (old_result,old_error) IS DISTINCT FROM (new_result,new_error) THEN RAISE EXCEPTION 'Rational boundary difference'; END IF;
    END LOOP;
    IF EXISTS (WITH vals AS (
        SELECT n,d FROM generate_series(-32,32) n CROSS JOIN generate_series(1,28) d
    ), samples(v) AS (
        SELECT jsonb_build_object('n',n::text,'d',d::text) FROM vals
        UNION ALL SELECT live_buy_core.portfolio_stock_q(n,d) FROM vals
        UNION ALL SELECT v FROM unnest(ARRAY[NULL,'null','1','[]','{}','{"n":1,"d":"1"}','{"n":"1","d":1}',
            '{"n":"1","d":"1","extra":null}','{"n":"-0","d":"1"}','{"n":"1","d":"0"}',
            '{"n":"1","d":"-1"}','{"n":"01","d":"1"}','{"n":"NaN","d":"1"}']::jsonb[]) v
        UNION ALL SELECT jsonb_build_object('n',bad,'d','1') FROM unnest(ARRAY[E'1\n',E'\n1',E'1\r',E'1\t','1e2','𝟙']) bad
        UNION ALL SELECT jsonb_build_object('n',repeat('9',i),'d','1') FROM generate_series(255,258) i
    ) SELECT FROM samples WHERE live_buy_core.valid_q(v) IS DISTINCT FROM live_buy_core.portfolio_stock_valid_q(v))
    THEN RAISE EXCEPTION 'Canonical monetary value differs'; END IF;
END
$compare$;
DO $revalidate$
DECLARE s uuid;
BEGIN
 PERFORM polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
 FOR s IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
  IF polygon_prefix_replay.refresh(s) IS DISTINCT FROM true
    OR live_buy_core.valid(s) IS DISTINCT FROM true OR polygon_buy.command_valid(s) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'Existing financial history did not revalidate'; END IF;
 END LOOP;
END $revalidate$;
\if :apply
COMMIT;
\else
ROLLBACK;
\endif
