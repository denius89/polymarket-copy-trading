-- The closed C06 control database exports only a verified opening balance.
BEGIN;
SET LOCAL search_path = pg_catalog;
-- The exporter and legacy enrollment take the same row lock. After a
-- successful export, the original ledger cannot start collecting that session.
CREATE TABLE pm_route.exported_c06 (
    session_id uuid PRIMARY KEY REFERENCES pm_route.sessions,
    opening_record jsonb NOT NULL
);
CREATE FUNCTION pm_route.refuse_legacy_c06_assignment() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    PERFORM FROM polygon.paper_sessions WHERE id=NEW.session_id FOR UPDATE;
    IF EXISTS (SELECT FROM pm_route.exported_c06 WHERE session_id=NEW.session_id) THEN
        RAISE EXCEPTION 'Session opening record assigned to a separate ledger' USING ERRCODE='55000';
    END IF;
    RETURN NEW;
END
$$;
CREATE TRIGGER refuse_legacy_c06_assignment
BEFORE INSERT OR UPDATE ON polygon_live_activity.assignments FOR EACH ROW
EXECUTE FUNCTION pm_route.refuse_legacy_c06_assignment();

CREATE FUNCTION pm_route.export_c06_finance(p_request uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE sid uuid; result jsonb;
BEGIN
    IF current_setting('transaction_isolation') <> 'serializable' THEN
        RAISE EXCEPTION 'C06 financial handoff requires SERIALIZABLE' USING ERRCODE='25001';
    END IF;
    SELECT s.id INTO sid FROM demo_delivery.start_receipts r
    JOIN polygon.paper_sessions s ON s.id=r.session_id
    WHERE r.outbox_id=p_request AND r.venue='polymarket'
    FOR UPDATE OF s;
    IF NOT FOUND THEN RETURN NULL; END IF;
    SELECT opening_record INTO result FROM pm_route.exported_c06 WHERE session_id=sid;
    IF FOUND THEN RETURN result; END IF;

    SELECT jsonb_build_object(
        'schemaVersion','polymarket-c06-finance-v1',
        'ledgerId',route.ledger_id,'requestId',event.id,'sessionId',s.id,'ownerId',s.user_id,
        'receiptId',receipt.id,'snapshotId',snap.id,'settingsId',settings.id,'fundingId',funding.id,
        'releaseId',demo_delivery.activation_release(),
        'traderRevisionId',s.trader_revision_id,'wallet',r.wallet,
        'startedAt',v00_session.utc(s.started_at),'expiresAt',v00_session.utc(s.evaluation_deadline_at),
        'timezone',s.iana_timezone,
        'budget',polygon.money(settings.budget_n,settings.budget_d),
        'fixedAmount',polygon.money(settings.fixed_n,settings.fixed_d),
        'marketLimit',polygon.money(settings.market_n,settings.market_d),
        'dailyLimit',polygon.money(settings.daily_n,settings.daily_d)
    ) INTO result
    FROM demo_delivery.start_receipts r
    JOIN polygon.paper_sessions s ON (s.id,s.trader_revision_id) = (r.session_id,r.trader_revision_id)
    JOIN polygon.user_session_slots slot ON (slot.id,slot.user_id,slot.current_session_id) = (s.slot_id,s.user_id,s.id)
    JOIN polygon.catalog_sources source ON source.id=s.source_id AND source.data_origin='public_api'
    JOIN polygon.outbox_events event ON (event.id,event.session_id,event.receipt_id) =
                                       (r.outbox_id,s.id,s.start_receipt_id)
    JOIN polygon.command_receipts receipt ON (receipt.id,receipt.user_id,receipt.result_session_id) =
                                            (event.receipt_id,s.user_id,s.id)
    JOIN polygon.settings_revisions settings ON (settings.id,settings.session_id,settings.command_receipt_id) =
                                                (s.current_settings_revision_id,s.id,receipt.id)
    JOIN polygon.funding_flows funding ON (funding.id,funding.session_id,funding.command_receipt_id) =
                                          (s.initial_funding_flow_id,s.id,receipt.id)
    JOIN polygon.session_snapshots snap ON (snap.session_id,snap.version,snap.settings_revision_id) =
                                            (s.id,s.current_snapshot_version,settings.id)
    JOIN pm_route.sessions route ON (route.session_id,route.owner_id)=(s.id,s.user_id)
    WHERE event.id=p_request AND r.venue='polymarket' AND event.kind='paper_session.started'
      AND event.consumer_name='paper_start_observer' AND event.schema_version='v1'
      AND receipt.command_type='C06' AND receipt.outcome='succeeded' AND s.lifecycle='active'
      AND s.version=1 AND snap.version=1 AND snap.content_state='EMPTY' AND snap.data_origin='public_api'
      AND settings.sizing_mode='fixed' AND demo_delivery.activation_release() IS NOT NULL
      AND s.evaluation_deadline_at>clock_timestamp() AND polygon.session_valid(s.id) IS TRUE
      AND NOT EXISTS (SELECT FROM polygon_live_activity.assignments WHERE session_id=sid)
      AND NOT EXISTS (SELECT FROM polygon_live_activity.stream WHERE session_id=sid)
      AND NOT EXISTS (SELECT FROM polygon_live_activity.observations WHERE session_id=sid)
      AND NOT EXISTS (SELECT FROM polygon_live_activity.decisions WHERE session_id=sid);
    IF result IS NOT NULL THEN
        INSERT INTO pm_route.exported_c06 VALUES(sid,result);
    END IF;
    RETURN result;
END
$$;
REVOKE ALL ON TABLE pm_route.exported_c06 FROM PUBLIC,polygon_executor;
REVOKE ALL ON FUNCTION pm_route.export_c06_finance(uuid),pm_route.refuse_legacy_c06_assignment() FROM PUBLIC,polygon_executor;
COMMIT;
