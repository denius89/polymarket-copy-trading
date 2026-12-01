-- Local Polymarket replay only. Recompute from immutable financial inputs at the
-- requested version; no prior projection, certificate, or saved balance is trusted.
BEGIN;
SET LOCAL search_path=pg_catalog;
DO $$
BEGIN
    IF current_database()<>'shadow_v00' OR current_setting('listen_addresses')<>''
       OR current_setting('data_directory') NOT LIKE '%/cct-%'
       OR to_regclass('polygon_buy.scale_validation_flush') IS NULL
       OR (SELECT encode(sha256(convert_to(prosrc,'UTF8')),'hex') FROM pg_proc
           WHERE oid='polygon_buy.scale_original_state_at(uuid,bigint,uuid,timestamptz)'::regprocedure)
          IS DISTINCT FROM '1ae2a2292ade7c211aa88345d540670c81ccda96f8ba7d750ada3c4b2a22d06d'
    THEN RAISE EXCEPTION 'Expected the reviewed isolated financial core'; END IF;
END $$;
SET LOCAL ROLE polygon_owner;
CREATE OR REPLACE FUNCTION live_buy_core.compute_state_at(sid uuid,v bigint,snapshot_id uuid,at_time timestamptz)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog SET plan_cache_mode=force_generic_plan AS $$
DECLARE
    scope live_buy_core.scopes;
    zero constant jsonb:='{"n":"0","d":"1"}';
    current_day date;
BEGIN
    SELECT * INTO scope FROM live_buy_core.scopes WHERE session_id=sid;
    IF NOT FOUND THEN RETURN NULL; END IF;
    current_day:=(at_time AT TIME ZONE scope.timezone_name)::date;
    -- The initial version predates any intent/execution. Verify the empty
    -- financial prefix directly, including when a prior schema was restored.
    IF v=1 AND NOT EXISTS(SELECT FROM live_buy_core.intents WHERE session_id=sid AND version<=v)
           AND NOT EXISTS(SELECT FROM live_buy_core.executions WHERE session_id=sid AND version<=v) THEN
        RETURN jsonb_build_object('schemaVersion','paper-buy-core-state-v1','sessionId',sid,'version',v::text,
            'snapshotId',snapshot_id,'cash',scope.budget,'reservedCash',zero,'freeCash',scope.budget,
            'cashExpenses',zero,'positions','[]'::jsonb,
            'daily',jsonb_build_array(jsonb_build_object('day',current_day::text,'used',zero,'reserved',zero)));
    END IF;
    RETURN (
        WITH intents AS MATERIALIZED (
            SELECT * FROM live_buy_core.intents WHERE session_id=sid AND version<=v
        ), executions AS MATERIALIZED (
            SELECT intent_id FROM live_buy_core.executions WHERE session_id=sid AND version<=v
        ), fills AS MATERIALIZED (
            SELECT f.intent_id,f.notional,f.net,f.cash_fee,(f.executed_at AT TIME ZONE scope.timezone_name)::date AS day
            FROM live_buy_core.fills f JOIN executions e USING(intent_id) WHERE f.session_id=sid
        ), pending AS MATERIALIZED (
            SELECT i.* FROM intents i WHERE NOT EXISTS(SELECT FROM executions e WHERE e.intent_id=i.id)
        ), markets AS (
            SELECT DISTINCT condition_id,token_id FROM intents
        ), holdings AS (
            SELECT i.condition_id,i.token_id,live_buy_core.sumq(f.notional) AS cost,live_buy_core.sumq(f.net) AS quantity
            FROM fills f JOIN intents i ON f.intent_id=i.id GROUP BY i.condition_id,i.token_id
        ), reservations AS (
            SELECT condition_id,token_id,live_buy_core.sumq(notional) AS reserved
            FROM pending GROUP BY condition_id,token_id
        ), days AS (
            SELECT quota_day AS day FROM intents UNION SELECT day FROM fills UNION SELECT current_day
        ), spent AS (
            SELECT day,live_buy_core.sumq(notional) AS used FROM fills GROUP BY day
        ), cash_totals AS (
            SELECT live_buy_core.subq(scope.budget,live_buy_core.sumq(live_buy_core.addq(notional,cash_fee))) AS cash,
                live_buy_core.sumq(cash_fee) AS expenses FROM fills
        ), pending_totals AS (
            SELECT live_buy_core.sumq(reserved_cash) AS cash,live_buy_core.sumq(notional) AS notional FROM pending
        )
        SELECT jsonb_build_object('schemaVersion','paper-buy-core-state-v1','sessionId',sid,'version',v::text,
            'snapshotId',snapshot_id,'cash',c.cash,'reservedCash',p.cash,'freeCash',live_buy_core.subq(c.cash,p.cash),
            'cashExpenses',c.expenses,'positions',COALESCE((SELECT jsonb_agg(jsonb_build_object(
                'conditionId',m.condition_id,'tokenId',m.token_id,'cost',COALESCE(h.cost,zero),
                'quantity',COALESCE(h.quantity,zero),'reserved',COALESCE(r.reserved,zero))
                ORDER BY m.condition_id COLLATE "C",m.token_id COLLATE "C")
                FROM markets m LEFT JOIN holdings h USING(condition_id,token_id)
                LEFT JOIN reservations r USING(condition_id,token_id)), '[]'::jsonb),
            'daily',(SELECT jsonb_agg(jsonb_build_object('day',d.day::text,'used',COALESCE(s.used,zero),
                'reserved',CASE WHEN d.day=current_day THEN p.notional ELSE zero END) ORDER BY d.day)
                FROM days d LEFT JOIN spent s USING(day)))
        FROM cash_totals c CROSS JOIN pending_totals p);
END $$;
COMMIT;
