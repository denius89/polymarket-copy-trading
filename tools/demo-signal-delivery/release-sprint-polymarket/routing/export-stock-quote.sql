-- Closed coordinator only. The stock issuer, not this exporter, certifies price,
-- depth, fee, finality and the book. This endpoint cannot issue a quote.
BEGIN;
SET LOCAL search_path=pg_catalog;

CREATE TABLE pm_route.stock_quote_exporters (
    session_id uuid PRIMARY KEY REFERENCES pm_route.exported_c06,
    exporter_oid oid NOT NULL
);

CREATE FUNCTION pm_route.export_stock_buy(
    p_session uuid, p_signal bigint, p_execution text, p_lease uuid, p_market jsonb
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE plan record; q jsonb; book jsonb; fill_list jsonb; source_ms bigint;
        signal_ms bigint; received_ms bigint; expiration_ms bigint;
BEGIN
    IF current_setting('transaction_isolation') <> 'serializable'
       OR current_setting('transaction_read_only') <> 'on'
       OR NOT EXISTS (
         SELECT FROM pm_route.stock_quote_exporters e JOIN pg_roles r ON r.oid=e.exporter_oid
         WHERE e.session_id=p_session AND r.rolname=session_user AND r.rolcanlogin
           AND NOT(r.rolsuper OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls)
           AND NOT EXISTS(SELECT FROM pg_auth_members m WHERE m.member=r.oid))
    THEN RAISE EXCEPTION 'Stock quote export is outside the assigned scope' USING ERRCODE='42501'; END IF;

    SELECT a.quote,a.book,a.reserve AS reserved,a.expires_at AS quote_expires,
           s.execution_key AS source_key,s.occurred_at,s.expires_at AS signal_expires,
           j.lease_until,route.owner_id,route.ledger_id,c.opening_record AS opening
    INTO STRICT plan
    FROM polygon_prefix_replay.pair_quote_attempt_history a
    JOIN polygon_prefix_replay.pair_quote_heads head ON
      (head.sid,head.signal_id,head.generation,head.execution_id,head.lease_token)=
      (a.sid,a.signal_id,a.generation,a.execution_id,a.lease_token)
    JOIN demo_delivery.jobs j ON (j.session_id,j.signal_id,j.lease_token)=(a.sid,a.signal_id,a.lease_token)
    JOIN demo_delivery.signals s ON s.id=j.signal_id
    JOIN pm_route.sessions route ON route.session_id=a.sid
    JOIN pm_route.exported_c06 c ON c.session_id=route.session_id
    JOIN polygon.paper_sessions session ON (session.id,session.user_id)=(route.session_id,route.owner_id)
    JOIN polygon.user_session_slots slot ON (slot.user_id,slot.current_session_id)=(session.user_id,session.id)
    WHERE (a.sid,a.signal_id,a.execution_id,a.lease_token)=(p_session,p_signal,p_execution,p_lease)
      AND a.generation=0 AND NOT head.first_apply_closed
      AND j.finished_at IS NULL AND j.lease_until>clock_timestamp()
      AND s.venue='polymarket' AND s.payload->>'kind'='polygon-finalized-buy'
      AND s.trader_key=c.opening_record->>'wallet'
      AND s.payload->'log'=a.quote->'normalizedLog'
      AND s.payload->'header'=a.quote#>'{estimate,evidence,sourceProof,header}'
      AND session.lifecycle='active' AND session.evaluation_deadline_at>clock_timestamp()
      AND NOT EXISTS (SELECT FROM demo_delivery.jobs prior
        WHERE prior.session_id=a.sid AND prior.signal_id<a.signal_id AND prior.finished_at IS NULL)
      AND demo_delivery.pair_live_canonical(p_session,p_signal) IS TRUE;

    q:=plan.quote;
    book:=plan.book;
    signal_ms:=(q#>>'{event,signalAtMs}')::bigint;
    source_ms:=(book->>'sourceTimestamp')::bigint;
    received_ms:=(book->>'receivedAtMs')::bigint;
    expiration_ms:=LEAST((q->>'expiresAtMs')::bigint,signal_ms+30000,source_ms+2000,received_ms+2000,
        floor(extract(epoch FROM least(plan.quote_expires,plan.signal_expires,plan.lease_until))*1000)::bigint);
    IF expiration_ms IS NULL OR expiration_ms<=floor(extract(epoch FROM clock_timestamp())*1000)
       OR signal_ms IS DISTINCT FROM floor(extract(epoch FROM plan.occurred_at)*1000)::bigint
       OR book IS DISTINCT FROM q#>'{estimate,book}'
       OR q->>'executionId' IS DISTINCT FROM p_execution
       OR q->>'sessionId' IS DISTINCT FROM p_session::text
       OR q->>'settingsId' IS DISTINCT FROM plan.opening->>'settingsId'
       OR polygon_live_activity.binding_shape(p_market) IS DISTINCT FROM true
       OR (p_market->>'conditionId',p_market->>'tokenId') IS DISTINCT FROM
          (q#>>'{event,marketId}',q#>>'{event,outcomeId}')
       OR (plan.reserved).session_id IS DISTINCT FROM p_session
       OR (plan.reserved).kind IS DISTINCT FROM 'reserve'
       OR (plan.reserved).book_ref IS DISTINCT FROM book->>'evidenceRef'
       OR (plan.reserved).request->>'commandId' IS DISTINCT FROM q->>'reserveCommandId'
       OR (plan.reserved).request->>'intentId' IS DISTINCT FROM q->>'intentId'
       OR (plan.reserved).request->>'observationId' IS DISTINCT FROM q->>'observationId'
       OR (plan.reserved).request->>'expectedVersion' IS DISTINCT FROM q->>'expectedVersion'
    THEN RAISE EXCEPTION 'Verified stock quote or its deadline changed' USING ERRCODE='55000'; END IF;

    SELECT jsonb_agg(leg.value - 'executedAt' ORDER BY leg.ordinal) INTO fill_list
    FROM jsonb_array_elements(polygon_prefix_replay.receipt_expected_fills(q,NULL))
      WITH ORDINALITY AS leg(value,ordinal);
    IF fill_list IS NULL OR jsonb_array_length(fill_list)<>jsonb_array_length(q#>'{estimate,fills}')
       OR (length(plan.opening->>'wallet')=42) IS DISTINCT FROM true
    THEN RAISE EXCEPTION 'Verified stock quote fills are incomplete' USING ERRCODE='23514'; END IF;

    RETURN jsonb_build_object('ledgerId',plan.ledger_id,'sessionId',p_session,'ownerId',plan.owner_id,
      'executionKey',p_execution,'signalId',p_signal::text,'sourceKey',plan.source_key,'generation',0,'lease',p_lease,
      'bookRef',book->>'evidenceRef','bookDigest',encode(sha256(convert_to(book::text,'UTF8')),'hex'),
      'signalAtMs',signal_ms,'sourceAtMs',source_ms,'receivedAtMs',received_ms,'expiresAtMs',expiration_ms,
      'reserve',(plan.reserved).request,'settleId',q->>'settleCommandId','confirmationId',q->>'confirmationId',
      'fills',fill_list,'marketTitle',p_market->'marketTitle','outcome',p_market->'outcome');
END
$$;
REVOKE ALL ON TABLE pm_route.stock_quote_exporters FROM PUBLIC;
REVOKE ALL ON FUNCTION pm_route.export_stock_buy(uuid,bigint,text,uuid,jsonb) FROM PUBLIC;
COMMIT;
