-- Install only on the closed Polygon coordinator, after the C06 exporter.
BEGIN;
SET LOCAL search_path=pg_catalog;

CREATE TABLE pm_route.held_book (
    signal_id bigint PRIMARY KEY REFERENCES demo_delivery.signals,
    book_ref text NOT NULL,
    book_digest text NOT NULL CHECK (book_digest ~ '^[0-9a-f]{64}$'),
    source_at_ms bigint NOT NULL,
    received_at_ms bigint NOT NULL
);
CREATE TABLE pm_route.held_buys (
    signal_id bigint NOT NULL,
    session_id uuid NOT NULL REFERENCES pm_route.exported_c06,
    ledger_id uuid NOT NULL REFERENCES pm_route.ledgers,
    ticket jsonb NOT NULL,
    PRIMARY KEY (signal_id,session_id),
    FOREIGN KEY (signal_id,session_id) REFERENCES demo_delivery.jobs
);
CREATE TABLE pm_route.acknowledged_buys (
    signal_id bigint NOT NULL,
    session_id uuid NOT NULL,
    receipt jsonb NOT NULL,
    PRIMARY KEY (signal_id,session_id),
    FOREIGN KEY (signal_id,session_id) REFERENCES pm_route.held_buys
);
CREATE FUNCTION pm_route.refuse_held_job_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN
 IF NOT EXISTS (SELECT FROM pm_route.held_buys h
     WHERE (h.signal_id,h.session_id)=(OLD.signal_id,OLD.session_id)) THEN
     IF TG_OP='DELETE' THEN RETURN OLD; END IF;
     RETURN NEW;
 END IF;
 IF TG_OP='UPDATE' AND NEW.finish_reason='acknowledged'
    AND (NEW.signal_id,NEW.session_id)=(OLD.signal_id,OLD.session_id)
    AND EXISTS (SELECT FROM pm_route.acknowledged_buys a
       WHERE (a.signal_id,a.session_id)=(OLD.signal_id,OLD.session_id))
 THEN RETURN NEW; END IF;
 RETURN NULL;
END
$$;
CREATE TRIGGER refuse_held_job_change BEFORE UPDATE OR DELETE ON demo_delivery.jobs
FOR EACH ROW EXECUTE FUNCTION pm_route.refuse_held_job_change();

-- Private verifier supplies the exact ticket while the existing queue lease is live.
CREATE FUNCTION pm_route.hold_imported_buy(p_ticket jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE sid uuid:=(p_ticket->>'sessionId')::uuid; signal bigint:=(p_ticket->>'signalId')::bigint;
  prior pm_route.held_buys; job demo_delivery.jobs; event demo_delivery.signals;
BEGIN
 IF current_setting('transaction_isolation')<>'serializable' OR p_ticket->'generation' IS DISTINCT FROM '0'::jsonb
    OR (p_ticket->>'executionKey' ~ '^[0-9a-f]{64}$') IS DISTINCT FROM true
    OR (p_ticket->>'bookDigest' ~ '^[0-9a-f]{64}$') IS DISTINCT FROM true
    OR (p_ticket->>'settleId')::uuid IS NULL OR (length(p_ticket->>'bookRef') BETWEEN 1 AND 512) IS DISTINCT FROM true
    OR (p_ticket->>'lease')::uuid IS NULL OR octet_length(p_ticket::text)>65536
 THEN RAISE EXCEPTION 'Invalid imported delivery ticket' USING ERRCODE='22023'; END IF;
 SELECT * INTO STRICT job FROM demo_delivery.jobs WHERE (signal_id,session_id)=(signal,sid) FOR UPDATE;
 SELECT * INTO prior FROM pm_route.held_buys WHERE (signal_id,session_id)=(signal,sid);
 IF FOUND THEN
  IF prior.ticket IS DISTINCT FROM p_ticket THEN
   RAISE EXCEPTION 'Imported delivery differs from held ticket' USING ERRCODE='23505';
  END IF;
  RETURN prior.ticket;
 END IF;
 SELECT * INTO STRICT event FROM demo_delivery.signals WHERE id=signal;
 IF job.lease_token IS DISTINCT FROM (p_ticket->>'lease')::uuid OR job.finished_at IS NOT NULL
    OR job.lease_until<=clock_timestamp()
    OR event.venue<>'polymarket' OR event.execution_key IS DISTINCT FROM p_ticket->>'sourceKey'
    OR event.payload->>'kind' IS DISTINCT FROM 'polygon-finalized-buy'
    OR event.occurred_at < clock_timestamp()-interval '30 seconds'
    OR (p_ticket->>'expiresAtMs')::bigint > floor(extract(epoch FROM least(event.expires_at,job.lease_until))*1000)
    OR (p_ticket->>'expiresAtMs')::bigint <= floor(extract(epoch FROM clock_timestamp())*1000)
    OR NOT EXISTS (SELECT FROM pm_route.exported_c06 c JOIN pm_route.sessions r USING(session_id)
        WHERE (r.session_id,r.owner_id,r.ledger_id)=(sid,(p_ticket->>'ownerId')::uuid,(p_ticket->>'ledgerId')::uuid)
          AND c.opening_record->>'wallet'=event.trader_key)
 THEN RAISE EXCEPTION 'Canonical imported delivery lease unavailable' USING ERRCODE='55000'; END IF;
 INSERT INTO pm_route.held_book VALUES(signal,p_ticket->>'bookRef',p_ticket->>'bookDigest',
     (p_ticket->>'sourceAtMs')::bigint,(p_ticket->>'receivedAtMs')::bigint)
 ON CONFLICT (signal_id) DO NOTHING;
 IF NOT EXISTS (SELECT FROM pm_route.held_book b WHERE (b.signal_id,b.book_ref,b.book_digest,b.source_at_ms,b.received_at_ms)
       =(signal,p_ticket->>'bookRef',p_ticket->>'bookDigest',
        (p_ticket->>'sourceAtMs')::bigint,(p_ticket->>'receivedAtMs')::bigint))
 THEN RAISE EXCEPTION 'Imported pair cannot use different books' USING ERRCODE='23514'; END IF;
 INSERT INTO pm_route.held_buys VALUES(signal,sid,(p_ticket->>'ledgerId')::uuid,p_ticket);
 RETURN p_ticket;
END
$$;

-- The coordinator obtains both committed holds before starting either debit.
CREATE FUNCTION pm_route.read_held_buy_pair(p_signal bigint, p_first uuid, p_second uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
 SELECT jsonb_agg(ticket ORDER BY session_id)
 FROM pm_route.held_buys WHERE signal_id=p_signal AND session_id IN (p_first,p_second)
 HAVING count(*)=2 AND p_first<>p_second
$$;

-- Grant only to the reconciler that has read the receipt from the pinned ledger.
-- This operation can settle a known COMMIT after the lease window has expired.
CREATE FUNCTION pm_route.ack_imported_buy(p_ticket jsonb,p_receipt jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE sid uuid:=(p_ticket->>'sessionId')::uuid; signal bigint:=(p_ticket->>'signalId')::bigint;
  held pm_route.held_buys; previous jsonb;
BEGIN
 IF current_setting('transaction_isolation')<>'serializable' THEN
  RAISE EXCEPTION 'Imported acknowledgement requires SERIALIZABLE' USING ERRCODE='25001';
 END IF;
 PERFORM FROM demo_delivery.jobs WHERE (signal_id,session_id)=(signal,sid) FOR UPDATE;
 SELECT * INTO STRICT held FROM pm_route.held_buys WHERE (signal_id,session_id)=(signal,sid);
 IF held.ticket IS DISTINCT FROM p_ticket OR p_receipt->>'sessionId' IS DISTINCT FROM sid::text
    OR p_receipt->>'commandId' IS DISTINCT FROM held.ticket->>'settleId'
    OR p_receipt->>'kind' IS DISTINCT FROM 'settle' OR (p_receipt->>'executionId')::uuid IS NULL
 THEN RAISE EXCEPTION 'Receipt differs from held imported delivery' USING ERRCODE='23514'; END IF;
 SELECT receipt INTO previous FROM pm_route.acknowledged_buys WHERE (signal_id,session_id)=(signal,sid);
 IF FOUND THEN
  IF previous IS DISTINCT FROM p_receipt THEN
   RAISE EXCEPTION 'Conflicting imported acknowledgement' USING ERRCODE='23505';
  END IF;
  RETURN;
 END IF;
 INSERT INTO pm_route.acknowledged_buys VALUES(signal,sid,p_receipt);
 UPDATE demo_delivery.jobs SET finish_reason='acknowledged',finished_at=clock_timestamp(),lease_token=NULL,lease_until=NULL
 WHERE (signal_id,session_id,lease_token)=(signal,sid,(held.ticket->>'lease')::uuid) AND finished_at IS NULL;
 IF NOT FOUND THEN RAISE EXCEPTION 'Held delivery changed before acknowledgement' USING ERRCODE='55000'; END IF;
 PERFORM pg_notify('demo_delivery_ready','');
END
$$;
REVOKE ALL ON TABLE pm_route.held_book,pm_route.held_buys,pm_route.acknowledged_buys FROM PUBLIC;
REVOKE ALL ON FUNCTION pm_route.refuse_held_job_change(),pm_route.hold_imported_buy(jsonb),
  pm_route.ack_imported_buy(jsonb,jsonb),pm_route.read_held_buy_pair(bigint,uuid,uuid) FROM PUBLIC;
COMMIT;
