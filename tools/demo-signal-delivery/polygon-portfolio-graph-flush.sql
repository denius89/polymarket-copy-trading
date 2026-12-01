-- Disposable financial-core load comparison. Compare the full stock graph once
-- just before draining its identical deferred triggers, then erase the marker.
BEGIN;
SET LOCAL search_path = pg_catalog;
DO $$
DECLARE contract record;
BEGIN
 IF current_database() !~ '^(postgres|pm_portfolio_([0-9]|1[0-5]))$' OR inet_server_addr() IS NOT NULL
    OR current_setting('listen_addresses') <> ''
    OR current_setting('data_directory') NOT LIKE '%/cct-pm-portfolios-%/pg'
    OR EXISTS (SELECT FROM live_buy_core.scopes)
    OR to_regnamespace('polygon_buy') IS NOT NULL
 THEN RAISE EXCEPTION 'Expected an empty private financial workload database'; END IF;

 FOR contract IN SELECT * FROM (VALUES
   ('live_buy_core.valid(uuid)', '723ac5969e101f5ba44679adad2c6de94f7a360df2194a6c731f790d771ab065'),
   ('live_buy_core.enforce()', '3063656639d446f87c181c27fcb5fd91b5f91af8f06dcb9dd21dea625891f0d8')
 ) AS signatures(signature, sha)
 LOOP
  IF (SELECT encode(sha256(convert_to(prosrc,'UTF8')),'hex') FROM pg_proc
      WHERE oid = to_regprocedure(contract.signature)) IS DISTINCT FROM contract.sha
  THEN RAISE EXCEPTION 'Unexpected graph validator %', contract.signature; END IF;
 END LOOP;

 IF (SELECT array_agg(tgrelid::regclass::text ORDER BY tgrelid::regclass::text)
     FROM pg_trigger t JOIN pg_constraint c ON c.oid = t.tgconstraint
     WHERE c.connamespace = 'live_buy_core'::regnamespace AND c.conname = 'complete_graph'
       AND t.tgfoid = 'live_buy_core.enforce()'::regprocedure
       AND t.tgenabled = 'O' AND t.tgdeferrable AND t.tginitdeferred
       AND t.tgnargs=0 AND t.tgqual IS NULL AND (t.tgtype, c.contype) = (29, 't')
   ) IS DISTINCT FROM ARRAY[
    'live_buy_core.audit','live_buy_core.executions','live_buy_core.fills','live_buy_core.heads',
    'live_buy_core.intents','live_buy_core.journal_entries','live_buy_core.lots',
    'live_buy_core.outbox','live_buy_core.positions','live_buy_core.receipts',
    'live_buy_core.reservation_events','live_buy_core.scopes','live_buy_core.snapshots']
   OR (SELECT count(*) FROM pg_constraint WHERE connamespace='live_buy_core'::regnamespace
       AND conname='complete_graph') <> 13
 THEN RAISE EXCEPTION 'Unexpected complete graph constraint set'; END IF;
END $$;

CREATE TABLE live_buy_core.portfolio_graph_flush (
 tx xid8 PRIMARY KEY,
 sid uuid NOT NULL
);
REVOKE ALL ON live_buy_core.portfolio_graph_flush FROM PUBLIC;

CREATE OR REPLACE FUNCTION live_buy_core.enforce() RETURNS trigger
 LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE target_sid uuid := COALESCE(NEW.session_id, OLD.session_id);
BEGIN
 IF (TG_OP <> 'UPDATE' OR OLD.session_id IS NOT DISTINCT FROM NEW.session_id)
    AND EXISTS (SELECT FROM live_buy_core.portfolio_graph_flush
                WHERE tx = pg_current_xact_id_if_assigned() AND sid = target_sid)
 THEN RETURN NULL; END IF;
 IF live_buy_core.valid(target_sid) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'incomplete financial graph' USING ERRCODE = '23514'; END IF;
 RETURN NULL;
END $$;

CREATE FUNCTION live_buy_core.flush_portfolio_graph(target_sid uuid) RETURNS void
 LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE current_tx xid8 := pg_current_xact_id_if_assigned();
BEGIN
 IF current_setting('transaction_isolation') <> 'serializable' OR current_tx IS NULL
    OR live_buy_core.valid(target_sid) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'incomplete financial graph' USING ERRCODE = '23514'; END IF;
 INSERT INTO live_buy_core.portfolio_graph_flush VALUES (current_tx, target_sid);
 SET CONSTRAINTS live_buy_core.complete_graph IMMEDIATE;
 DELETE FROM live_buy_core.portfolio_graph_flush WHERE tx = current_tx;
END $$;
REVOKE ALL ON FUNCTION live_buy_core.flush_portfolio_graph(uuid) FROM PUBLIC;
COMMIT;
