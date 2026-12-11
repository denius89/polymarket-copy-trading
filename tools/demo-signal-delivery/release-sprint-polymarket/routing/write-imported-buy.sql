-- Dedicated closed financial ledger. Grants are per-session issuer/writer only.
BEGIN;
SET LOCAL search_path=pg_catalog;

CREATE TABLE pm_route.buy_actors (
    session_id uuid PRIMARY KEY REFERENCES pm_route.c06_finance,
    issuer_oid oid NOT NULL,
    writer_oid oid NOT NULL CHECK (writer_oid<>issuer_oid)
);
CREATE TABLE pm_route.buy_quotes (
    session_id uuid NOT NULL REFERENCES pm_route.buy_actors,
    execution_key text NOT NULL CHECK (execution_key ~ '^[0-9a-f]{64}$'),
    signal_id bigint NOT NULL CHECK (signal_id>0),
    settle_id uuid NOT NULL,
    ticket jsonb NOT NULL,
    PRIMARY KEY (session_id,execution_key),
    UNIQUE (session_id,signal_id),
    UNIQUE (session_id,settle_id)
);
CREATE TABLE pm_route.buy_outcomes (
    session_id uuid NOT NULL,
    execution_key text NOT NULL,
    settle_id uuid NOT NULL,
    PRIMARY KEY (session_id,execution_key),
    UNIQUE (session_id,settle_id),
    FOREIGN KEY (session_id,execution_key) REFERENCES pm_route.buy_quotes,
    FOREIGN KEY (session_id,settle_id) REFERENCES live_buy_core.receipts(session_id,command_id)
);
CREATE TRIGGER immutable_buy_quotes BEFORE UPDATE OR DELETE OR TRUNCATE ON pm_route.buy_quotes
FOR EACH STATEMENT EXECUTE FUNCTION pm_route.immutable_c06_finance();
CREATE TRIGGER immutable_buy_outcomes BEFORE UPDATE OR DELETE OR TRUNCATE ON pm_route.buy_outcomes
FOR EACH STATEMENT EXECUTE FUNCTION pm_route.immutable_c06_finance();

CREATE FUNCTION pm_route.buy_scope(p jsonb, issuer boolean) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
 SELECT current_setting('transaction_isolation')='serializable'
   AND pm_route.matches((p->>'ledgerId')::uuid,(p->>'sessionId')::uuid,(p->>'ownerId')::uuid)
   AND EXISTS(SELECT FROM pm_route.buy_actors a JOIN pg_roles r
     ON r.oid=CASE WHEN issuer THEN a.issuer_oid ELSE a.writer_oid END
     WHERE a.session_id=(p->>'sessionId')::uuid AND r.rolname=session_user
       AND r.rolcanlogin AND NOT (r.rolsuper OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls)
       AND NOT EXISTS(SELECT FROM pg_auth_members m WHERE m.member=r.oid))
$$;

CREATE FUNCTION pm_route.buy_fresh(ticket jsonb, at_ms bigint) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$
 SELECT COALESCE(
   (ticket->>'signalAtMs')::bigint BETWEEN at_ms-30000 AND at_ms
   AND (ticket->>'sourceAtMs')::bigint BETWEEN at_ms-2000 AND at_ms
   AND (ticket->>'receivedAtMs')::bigint BETWEEN at_ms-2000 AND at_ms
   AND (ticket->>'expiresAtMs')::bigint > at_ms
   AND (ticket->>'expiresAtMs')::bigint <= LEAST((ticket->>'signalAtMs')::bigint+30000,
       (ticket->>'sourceAtMs')::bigint+2000,(ticket->>'receivedAtMs')::bigint+2000),
   false)
$$;

-- Only the reviewed upstream issuer may call this function. The ticket is
-- the issuer's verified reserve/fills, not a financial request from the writer.
CREATE FUNCTION pm_route.stage_imported_buy(p_ticket jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE sid uuid; previous jsonb; seed jsonb; reserve_request jsonb; fill jsonb;
 quantity jsonb := live_buy_core.q(0,1); debit jsonb := live_buy_core.q(0,1);
 fill_count integer;
BEGIN
 IF live_buy_core.keys(p_ticket,ARRAY['ledgerId','sessionId','ownerId','executionKey','signalId','bookRef','lease',
      'signalAtMs','sourceAtMs','receivedAtMs','expiresAtMs','reserve','settleId','confirmationId','fills','sourceKey','generation',
      'marketTitle','outcome','bookDigest']) IS DISTINCT FROM true
    OR octet_length(p_ticket::text)>65536 OR pm_route.buy_scope(p_ticket,true) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'Imported quote issuer refused' USING ERRCODE='42501'; END IF;
 sid:=(p_ticket->>'sessionId')::uuid;
 SELECT q.ticket INTO previous FROM pm_route.buy_quotes q
 WHERE q.session_id=sid AND q.execution_key=p_ticket->>'executionKey';
 IF FOUND THEN
  IF previous IS DISTINCT FROM p_ticket THEN
   RAISE EXCEPTION 'Previously staged quote differs' USING ERRCODE='23505';
  END IF;
  RETURN;
 END IF;
 SELECT finance.seed INTO STRICT seed FROM pm_route.c06_finance finance WHERE finance.session_id=sid;
 reserve_request:=p_ticket->'reserve';
 IF p_ticket->'generation' IS DISTINCT FROM '0'::jsonb
    OR (p_ticket->>'bookDigest' ~ '^[0-9a-f]{64}$') IS DISTINCT FROM true
    OR (p_ticket->>'sourceKey' ~ '^137:0x[0-9a-f]{64}:[0-9]{1,6}$') IS DISTINCT FROM true
    OR pm_route.buy_fresh(p_ticket,floor(extract(epoch FROM clock_timestamp())*1000)::bigint) IS DISTINCT FROM true
    OR (p_ticket->>'lease')::uuid IS NULL OR (p_ticket->>'confirmationId')::uuid IS NULL
    OR (length(p_ticket->>'bookRef') BETWEEN 1 AND 512) IS DISTINCT FROM true
    OR (length(btrim(p_ticket->>'marketTitle')) BETWEEN 1 AND 2048 AND p_ticket->>'marketTitle' !~ '[[:cntrl:]]') IS DISTINCT FROM true
    OR (length(btrim(p_ticket->>'outcome')) BETWEEN 1 AND 256 AND p_ticket->>'outcome' !~ '[[:cntrl:]]') IS DISTINCT FROM true
    OR live_buy_core.shape(reserve_request,'reserve') IS DISTINCT FROM true
    OR reserve_request->'sizingRevisionId' IS DISTINCT FROM seed->'settingsId'
    OR reserve_request->'admissionRevisionId' IS DISTINCT FROM seed->'settingsId'
    OR live_buy_core.cmp(live_buy_core.addq(reserve_request->'desiredNotional',reserve_request->'feeCashBound'),
        seed->'fixedAmount') > 0
    OR (reserve_request->>'delayMs') IS DISTINCT FROM '0'
    OR (p_ticket->>'settleId')::uuid=(reserve_request->>'commandId')::uuid
    OR jsonb_typeof(p_ticket->'fills') IS DISTINCT FROM 'array'
 THEN RAISE EXCEPTION 'Imported quote or expiry refused' USING ERRCODE='22023'; END IF;
 fill_count:=jsonb_array_length(p_ticket->'fills');
 IF fill_count NOT BETWEEN 1 AND 128 THEN
  RAISE EXCEPTION 'Imported fills missing or oversized' USING ERRCODE='22023';
 END IF;
 FOR fill IN SELECT value FROM jsonb_array_elements(p_ticket->'fills') LOOP
  IF live_buy_core.keys(fill,ARRAY['fillId','price','quantityGross','quantityFee','cashFee']) IS DISTINCT FROM true
    OR (fill->>'fillId')::uuid IS NULL OR live_buy_core.positive(fill->'price') IS DISTINCT FROM true
    OR live_buy_core.positive(fill->'quantityGross') IS DISTINCT FROM true
    OR fill->'quantityFee' IS DISTINCT FROM live_buy_core.q(0,1)
    OR live_buy_core.nonnegative(fill->'cashFee') IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'Imported fill is invalid' USING ERRCODE='22023'; END IF;
  quantity:=live_buy_core.addq(quantity,fill->'quantityGross');
  debit:=live_buy_core.addq(debit,live_buy_core.addq(
    live_buy_core.mulq(fill->'price',fill->'quantityGross'),fill->'cashFee'));
 END LOOP;
 IF quantity IS DISTINCT FROM reserve_request->'fullQuantity'
    OR live_buy_core.cmp(debit,seed->'fixedAmount')>0
    OR (SELECT count(DISTINCT value->>'fillId') FROM jsonb_array_elements(p_ticket->'fills'))<>fill_count
 THEN RAISE EXCEPTION 'Imported fill totals differ' USING ERRCODE='22023'; END IF;
 INSERT INTO pm_route.buy_quotes VALUES(sid,p_ticket->>'executionKey',(p_ticket->>'signalId')::bigint,
     (p_ticket->>'settleId')::uuid,p_ticket);
END
$$;

CREATE FUNCTION pm_route.imported_buy_receipt(scope jsonb, execution text, expected_ticket jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE receipt jsonb; staged jsonb;
BEGIN
 IF pm_route.buy_scope(scope,false) IS DISTINCT FROM true THEN
  RAISE EXCEPTION 'Imported buy reader refused' USING ERRCODE='42501';
 END IF;
 SELECT q.ticket INTO staged FROM pm_route.buy_quotes q
 WHERE q.session_id=(scope->>'sessionId')::uuid AND q.execution_key=execution;
 IF FOUND AND staged IS DISTINCT FROM expected_ticket THEN
  RAISE EXCEPTION 'Imported quote differs from held ticket' USING ERRCODE='23514';
 END IF;
 SELECT r.result INTO receipt FROM pm_route.buy_outcomes o JOIN live_buy_core.receipts r
   ON (r.session_id,r.command_id)=(o.session_id,o.settle_id)
 WHERE o.session_id=(scope->>'sessionId')::uuid AND o.execution_key=execution;
 RETURN receipt;
END
$$;

CREATE FUNCTION pm_route.apply_imported_buy(scope jsonb, execution text, expected_ticket jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE sid uuid:=(scope->>'sessionId')::uuid; q pm_route.buy_quotes; settled jsonb;
 admitted timestamptz; at_wire text; fill_list jsonb; reserve_request jsonb;
BEGIN
 IF pm_route.buy_scope(scope,false) IS DISTINCT FROM true THEN
  RAISE EXCEPTION 'Imported buy writer refused' USING ERRCODE='42501';
 END IF;
 SELECT * INTO STRICT q FROM pm_route.buy_quotes x
 WHERE x.session_id=sid AND x.execution_key=execution;
 IF q.ticket IS DISTINCT FROM expected_ticket THEN
  RAISE EXCEPTION 'Imported quote differs from held ticket' USING ERRCODE='23514';
 END IF;
 settled:=pm_route.imported_buy_receipt(scope,execution,expected_ticket);
 IF settled IS NOT NULL THEN RETURN settled; END IF;
 IF pm_route.buy_fresh(q.ticket,floor(extract(epoch FROM clock_timestamp())*1000)::bigint) IS DISTINCT FROM true
    OR NOT EXISTS(SELECT FROM pm_route.c06_finance WHERE session_id=sid AND (seed->>'expiresAt')::timestamptz>clock_timestamp())
 THEN RAISE EXCEPTION 'Imported quote expired before accounting' USING ERRCODE='55000'; END IF;
 reserve_request:=q.ticket->'reserve';
 PERFORM live_buy_core.reserve(sid,reserve_request);
 SELECT admitted_at INTO STRICT admitted FROM live_buy_core.intents
 WHERE session_id=sid AND id=(reserve_request->>'intentId')::uuid;
 admitted:=date_trunc('milliseconds',admitted)
   + CASE WHEN admitted=date_trunc('milliseconds',admitted) THEN interval '0 milliseconds' ELSE interval '1 millisecond' END;
 IF admitted>clock_timestamp() THEN PERFORM pg_sleep(GREATEST(0,extract(epoch FROM admitted-clock_timestamp()))); END IF;
 at_wire:=to_char(admitted AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
 SELECT jsonb_agg(f.payload||jsonb_build_object('executedAt',at_wire) ORDER BY f.ordinal)
 INTO STRICT fill_list FROM jsonb_array_elements(q.ticket->'fills') WITH ORDINALITY AS f(payload,ordinal);
 settled:=live_buy_core.settle(sid,jsonb_build_object('commandId',q.settle_id,'intentId',reserve_request->'intentId',
    'expectedVersion',((reserve_request->>'expectedVersion')::bigint+1)::text,
    'evidenceRef',reserve_request->'evidenceRef','confirmationId',q.ticket->'confirmationId','fills',fill_list));
 INSERT INTO pm_route.buy_outcomes VALUES(sid,execution,q.settle_id);
 SET CONSTRAINTS ALL IMMEDIATE;
 IF pm_route.buy_fresh(q.ticket,floor(extract(epoch FROM clock_timestamp())*1000)::bigint) IS DISTINCT FROM true
    OR NOT EXISTS(SELECT FROM pm_route.c06_finance WHERE session_id=sid AND (seed->>'expiresAt')::timestamptz>clock_timestamp())
 THEN RAISE EXCEPTION 'Imported quote expired during accounting' USING ERRCODE='55000'; END IF;
 RETURN settled;
END
$$;

REVOKE ALL ON TABLE pm_route.buy_actors,pm_route.buy_quotes,pm_route.buy_outcomes FROM PUBLIC;
REVOKE ALL ON FUNCTION pm_route.buy_scope(jsonb,boolean),pm_route.buy_fresh(jsonb,bigint),
  pm_route.stage_imported_buy(jsonb),pm_route.apply_imported_buy(jsonb,text,jsonb),
  pm_route.imported_buy_receipt(jsonb,text,jsonb) FROM PUBLIC;
COMMIT;
