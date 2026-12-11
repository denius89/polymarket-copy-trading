-- Closed C06 integration. Run as the registry owner in the control database.
BEGIN;
SET LOCAL search_path = pg_catalog;
DO $gate$
BEGIN
    IF current_database() <> 'shadow_v00'
       OR NOT EXISTS (SELECT FROM demo_delivery.pilot_marker WHERE kind = 'isolated-public-market-pilot-v1')
       OR demo_delivery.activation_release() IS NULL
    THEN RAISE EXCEPTION 'Expected the closed C06 control database'; END IF;
END
$gate$;

CREATE TABLE IF NOT EXISTS pm_route.exported_c06 (
    session_id uuid PRIMARY KEY REFERENCES pm_route.sessions,
    opening_record jsonb NOT NULL
);
REVOKE ALL ON TABLE pm_route.exported_c06 FROM PUBLIC,polygon_executor;

-- Uses the original C06 receipt and the observer's request. UUIDs of an owner
-- or session supplied by the provisioning caller never determine the assignment.
CREATE FUNCTION pm_route.assign_c06(p_request uuid, p_ledger uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE target record; previous uuid;
BEGIN
    SELECT s.id AS session_id, s.user_id AS owner_id, setup.admitted AS is_public
    INTO target
    FROM demo_delivery.start_receipts r
    JOIN polygon.paper_sessions s ON (s.id,s.trader_revision_id) = (r.session_id,r.trader_revision_id)
    JOIN polygon.outbox_events event ON (event.id,event.session_id,event.receipt_id) =
                                       (r.outbox_id,r.session_id,s.start_receipt_id)
    JOIN polygon.command_receipts confirmation ON (confirmation.id,confirmation.result_session_id,confirmation.user_id) =
                                                 (event.receipt_id,s.id,s.user_id)
    CROSS JOIN LATERAL (
        SELECT source.data_origin = 'public_api' AS admitted FROM polygon.catalog_sources source
        WHERE source.id = s.source_id
    ) setup
    WHERE r.outbox_id = p_request AND r.venue = 'polymarket'
      AND event.kind = 'paper_session.started' AND event.consumer_name = 'paper_start_observer'
      AND event.schema_version = 'v1' AND confirmation.command_type = 'C06'
      AND confirmation.outcome = 'succeeded';

    IF NOT FOUND OR target.is_public IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'Confirmed Polymarket C06 request unavailable' USING ERRCODE = '55000';
    END IF;
    previous := pm_route.lookup(target.session_id,target.owner_id);
    IF previous IS NULL AND NOT EXISTS (
        SELECT FROM demo_delivery.pending_demo_assignments('polymarket') p
        WHERE (p.request_id,p.session_id,p.owner_id) = (p_request,target.session_id,target.owner_id)
    ) THEN
        RAISE EXCEPTION 'Polymarket C06 is not pending provisioning' USING ERRCODE = '55000';
    END IF;
    RETURN pm_route.assign(target.session_id,target.owner_id,p_ledger);
END
$$;

-- The stock API authenticates centrally and supports a null session selector
-- when the user returns to the current session after login. Credentials never
-- need to leave this database.
CREATE FUNCTION polygon.pm_financial_route_v1(p jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE a jsonb; sid uuid; owner_id uuid; ledger uuid;
BEGIN
    IF polygon.exact_keys(p,ARRAY['auth','session_id']) IS DISTINCT FROM true
       OR (p->'session_id'<>'null' AND polygon.uuid_text(p->>'session_id') IS DISTINCT FROM true)
    THEN RETURN polygon.err('INVALID_REQUEST',400); END IF;
    a := polygon.guard(p->'auth');
    IF a->>'http' IS DISTINCT FROM '200' THEN RETURN a; END IF;
    owner_id := (a->>'user_id')::uuid;
    IF p->'session_id' = 'null' THEN
        SELECT current_session_id INTO sid FROM polygon.user_session_slots WHERE user_id = owner_id;
    ELSE
        sid := (p->>'session_id')::uuid;
    END IF;
    IF sid IS NOT NULL AND NOT EXISTS (
        SELECT FROM polygon.paper_sessions WHERE id = sid AND user_id = owner_id
    ) THEN RETURN polygon.err('RESOURCE_NOT_FOUND',404); END IF;
    ledger := pm_route.lookup(sid,owner_id);
    IF ledger IS NULL AND EXISTS (SELECT FROM pm_route.sessions WHERE session_id=sid)
    THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
    RETURN jsonb_build_object('http',200,'sessionId',sid,'ownerId',owner_id,'ledgerId',ledger,
        'imported',EXISTS(SELECT FROM pm_route.exported_c06 WHERE session_id=sid));
END
$$;

REVOKE ALL ON FUNCTION pm_route.assign_c06(uuid,uuid) FROM PUBLIC,polygon_executor;
REVOKE ALL ON FUNCTION polygon.pm_financial_route_v1(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION polygon.pm_financial_route_v1(jsonb) TO polygon_executor;
COMMIT;
