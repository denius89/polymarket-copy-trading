\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path=pg_catalog;
SET LOCAL statement_timeout='5s';

-- Operator reconciliation by the exact C06 request. Output contains no credentials.
-- An absent row means unavailable or incomplete, never a safe blind retry.
SELECT jsonb_build_object(
  'requestId', r.outbox_id, 'sessionId', s.id, 'ownerId', s.user_id,
  'runId', a.run_id, 'traderRevisionId', s.trader_revision_id,
  'settingsRevisionId', s.current_settings_revision_id,
  'wallet', r.wallet, 'venue', r.venue, 'writerRole', a.writer_role,
  'issuerRole', i.issuer_role, 'sessionExpiresAt', s.evaluation_deadline_at,
  'fixedDebit', jsonb_build_object('n', st.fixed_n::text, 'd', st.fixed_d::text),
  'activationAnchor', polygon_buy.start_receipt(s.id),
  'queueBound', w.writer_oid IS NOT DISTINCT FROM a.writer_oid,
  'serviceConfirmed', j.activated_at IS NOT NULL
)
FROM demo_delivery.activation_requests j
JOIN demo_delivery.start_receipts r ON (r.outbox_id,r.session_id)=(j.request_id,j.session_id)
JOIN demo_delivery.subscriptions sub ON (sub.session_id,sub.venue,sub.trader_key)=(r.session_id,r.venue,r.wallet)
JOIN polygon.paper_sessions s ON (s.id,s.trader_revision_id)=(r.session_id,r.trader_revision_id)
JOIN polygon.user_session_slots slot ON (slot.id,slot.user_id,slot.current_session_id)=(s.slot_id,s.user_id,s.id)
JOIN polygon.settings_revisions st ON (st.id,st.session_id)=(s.current_settings_revision_id,s.id)
JOIN polygon_live_activity.assignments a ON (a.session_id,a.user_id,a.revision_id,a.owner_address)
                                            =(s.id,s.user_id,s.trader_revision_id,r.wallet)
JOIN polygon_live_activity.release_record rel ON rel.singleton AND rel.run_id=a.run_id
JOIN polygon_buy.issuer_scopes i ON (i.session_id,i.wallet,i.settings_id)=(s.id,r.wallet,st.id)
LEFT JOIN demo_delivery.session_writers w ON w.session_id=s.id
WHERE j.request_id=:'request_id'::uuid AND s.user_id=:'owner_id'::uuid
  AND current_database()='shadow_v00' AND inet_server_addr() IS NULL AND session_user='postgres'
  AND a.database_name=current_database() AND rel.database_name=current_database()
  AND rel.database_oid=(SELECT oid FROM pg_database WHERE datname=current_database())
  AND rel.system_identifier=:'cluster_id'
  AND (pg_control_system()).system_identifier::text=rel.system_identifier
  AND rel.manifest_sha256=:'manifest_sha256'
  AND a.run_id=:'run_id'::uuid AND a.run_id=demo_delivery.activation_release()
  AND r.venue='polymarket' AND st.sizing_mode='fixed' AND demo_delivery.app_subscription_current(s.id)
  AND demo_delivery.app_financial_writer(s.id,r.venue)=a.writer_oid;
COMMIT;
