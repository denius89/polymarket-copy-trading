-- Disposable portfolio workload. Keep one serializable transaction and one
-- shared deadline, while avoiding separate client round trips inside it.
BEGIN;
SET LOCAL search_path=pg_catalog;
DO $$
BEGIN
 IF current_database() !~ '^(postgres|pm_portfolio_([0-9]|1[0-5]))$'
    OR current_setting('listen_addresses')<>'' OR inet_server_addr() IS NOT NULL
    OR current_setting('data_directory') NOT LIKE '%/cct-pm-portfolios-%/pg'
    OR to_regprocedure('live_buy_core.research_tail_valid(uuid,bigint)') IS NULL
 THEN RAISE EXCEPTION 'Expected the disposable native portfolio workload'; END IF;
END $$;

CREATE FUNCTION live_buy_core.portfolio_purchase_once(
 target_sid uuid, reserve_request jsonb, settle_request jsonb, expiry timestamptz, commit_budget_ms int
) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE t timestamptz; at_millis timestamptz; at_wire text; fill_list jsonb; receipt jsonb;
        reserve_ms numeric; settle_ms numeric; constraints_ms numeric; used_tail boolean;
BEGIN
 IF expiry IS NULL OR (commit_budget_ms BETWEEN 0 AND 100) IS DISTINCT FROM true
    OR live_buy_core.portfolio_begin_tail(target_sid,reserve_request,(settle_request->>'commandId')::uuid) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'Invalid portfolio purchase'; END IF;
 t:=clock_timestamp();
 PERFORM live_buy_core.reserve(target_sid,reserve_request);
 reserve_ms:=extract(epoch FROM clock_timestamp()-t)*1000;
 SELECT date_trunc('milliseconds',i.admitted_at) +
   CASE WHEN i.admitted_at = date_trunc('milliseconds',i.admitted_at)
        THEN interval '0 milliseconds' ELSE interval '1 millisecond' END
 INTO STRICT at_millis FROM live_buy_core.intents i
 WHERE (i.session_id,i.id)=(target_sid,(reserve_request->>'intentId')::uuid);
 IF at_millis>clock_timestamp() THEN
  PERFORM pg_sleep(GREATEST(0,extract(epoch FROM at_millis-clock_timestamp())));
 END IF;
 at_wire:=to_char(at_millis AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
 SELECT jsonb_agg(f.payload||jsonb_build_object('executedAt',at_wire) ORDER BY f.ordinal)
 INTO STRICT fill_list FROM jsonb_array_elements(settle_request->'fills') WITH ORDINALITY AS f(payload,ordinal);
 settle_request:=jsonb_set(settle_request,'{fills}',fill_list);
 t:=clock_timestamp();
 receipt:=live_buy_core.settle(target_sid,settle_request);
 settle_ms:=extract(epoch FROM clock_timestamp()-t)*1000;

 t:=clock_timestamp();
 used_tail:=live_buy_core.portfolio_finish_tail(target_sid);
 SET CONSTRAINTS ALL IMMEDIATE;
 constraints_ms:=extract(epoch FROM clock_timestamp()-t)*1000;
 IF clock_timestamp()+commit_budget_ms*interval '1 millisecond'>=expiry
 THEN RAISE EXCEPTION 'Replay order book expired' USING ERRCODE='P0001'; END IF;
 RETURN jsonb_build_object('request',settle_request,'receipt',receipt,'usedTail',used_tail,
    'reserveMs',reserve_ms,'settleMs',settle_ms,'constraintsMs',constraints_ms);
END $$;

REVOKE ALL ON FUNCTION live_buy_core.portfolio_purchase_once(uuid,jsonb,jsonb,timestamptz,integer) FROM PUBLIC;
COMMIT;
