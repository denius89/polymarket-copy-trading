-- Timing experiment on a frozen, already reconciled local portfolio fixture.
-- This function has no trigger/caller in the write path. Its premise is an
-- independently verified immutable prefix, which the write path must prove.
BEGIN;
SET LOCAL search_path=pg_catalog;
DO $$
DECLARE original text;
        needle text;
        target text;
BEGIN
 IF current_database() !~ '^(postgres|pm_portfolio_([0-9]|1[0-5]))$'
    OR current_setting('listen_addresses')<>'' OR inet_server_addr() IS NOT NULL
    OR current_setting('data_directory') NOT LIKE '%/cct-pm-portfolios-%/pg'
    OR to_regprocedure('live_buy_core.portfolio_stock_state_at(uuid,bigint,uuid,timestamptz)') IS NULL
 THEN RAISE EXCEPTION 'Expected the disposable native portfolio workload'; END IF;
 SELECT prosrc INTO STRICT original FROM pg_proc WHERE oid='live_buy_core.valid(uuid)'::regprocedure;
 IF encode(sha256(convert_to(original,'UTF8')),'hex') <>
    '723ac5969e101f5ba44679adad2c6de94f7a360df2194a6c731f790d771ab065'
 THEN RAISE EXCEPTION 'Unexpected stock portfolio verifier'; END IF;
 target:=original;
 FOREACH needle IN ARRAY ARRAY[
  'FROM live_buy_core.snapshots WHERE session_id=sid ORDER BY version LOOP',
  'FROM live_buy_core.receipts WHERE session_id=sid LOOP',
  'FROM live_buy_core.intents WHERE session_id=sid LOOP'
 ] LOOP
  IF cardinality(string_to_array(target,needle))<>2
  THEN RAISE EXCEPTION 'Unexpected verifier loop'; END IF;
  target:=replace(target,needle,replace(needle,'WHERE session_id=sid','WHERE session_id=sid AND version>prior_version'));
 END LOOP;
 needle:=' IF s.session_id IS NULL OR h IS NULL THEN RETURN false;END IF;';
 IF cardinality(string_to_array(target,needle))<>2 THEN RAISE EXCEPTION 'Unexpected head check'; END IF;
 target:=replace(target,needle,needle||$guard$
 IF (prior_version>=1 AND h=prior_version+2) IS DISTINCT FROM true
    OR NOT EXISTS (
     SELECT FROM live_buy_core.receipts reservation
     JOIN live_buy_core.receipts payment USING(session_id,intent_id)
     WHERE reservation.session_id=sid AND reservation.version=prior_version+1
       AND reservation.kind='reserve' AND payment.version=h AND payment.kind='settle'
   ) THEN RETURN false; END IF;
 $guard$);
 EXECUTE format('CREATE FUNCTION live_buy_core.research_tail_valid(sid uuid,prior_version bigint)
    RETURNS boolean LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS %L',target);
END $$;
REVOKE ALL ON FUNCTION live_buy_core.research_tail_valid(uuid,bigint) FROM PUBLIC;
COMMIT;
