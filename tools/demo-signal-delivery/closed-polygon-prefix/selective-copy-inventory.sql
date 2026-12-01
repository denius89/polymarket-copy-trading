-- Read-only inventory for the two intended closed Oracle Polymarket sessions.
-- No rows are exported. IDs are supplied by the closed environment operator.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path = pg_catalog;
SET LOCAL statement_timeout = '8s';
SET LOCAL lock_timeout = '500ms';
SELECT set_config('cct.expected_cluster', :'cluster_id', true),
       set_config('cct.expected_release', :'release_id', true),
       set_config('cct.first_session', :'first_session', true),
       set_config('cct.second_session', :'second_session', true) \gset
DO $guard$
BEGIN
 IF current_database() <> 'shadow_v00'
 OR (SELECT system_identifier::text FROM pg_control_system())
      IS DISTINCT FROM current_setting('cct.expected_cluster')
 OR NOT EXISTS (
   SELECT FROM polygon_live_activity.release_record
   WHERE singleton AND database_name = current_database()
     AND run_id = current_setting('cct.expected_release')::uuid
 )
 OR 2 <> (
   SELECT count(*) FROM polygon_live_activity.assignments
   WHERE session_id IN (current_setting('cct.first_session')::uuid,
                        current_setting('cct.second_session')::uuid)
 )
 THEN RAISE EXCEPTION 'Unexpected closed Polymarket source'; END IF;
END
$guard$;

WITH target(ord, id) AS (
 VALUES (1, current_setting('cct.first_session')::uuid),
        (2, current_setting('cct.second_session')::uuid)
)
SELECT jsonb_build_object(
 'format', 'closed-polymarket-copy-inventory-v1',
 'twoOwners', count(DISTINCT p.user_id) = 2,
 'sameSourceWallet', count(DISTINCT a.owner_address) = 1,
 'sessions', jsonb_agg(jsonb_build_object(
   'session', t.ord, 'version', p.version, 'snapshotVersion', p.current_snapshot_version,
   'ledgerSequence', p.current_ledger_sequence, 'lifecycle', p.lifecycle,
   'cursor', st.checkpoint, 'writerLogin', writer.rolcanlogin,
   'coreVersion', head.version, 'availableCash', snap.data->'freeCash',
   'reservedCash', snap.data->'reservedCash', 'positions', jsonb_array_length(snap.data->'positions'),
   'activityRows', (SELECT count(*) FROM live_buy_core.outbox WHERE session_id = t.id),
   'financeReceipts', (SELECT count(*) FROM live_buy_core.receipts WHERE session_id = t.id),
   'archiveOperations', (SELECT count(*) FROM polygon_live_activity.operations WHERE session_id = t.id),
   'archiveObservations', (SELECT count(*) FROM polygon_live_activity.observations WHERE session_id = t.id),
   'queueJobs', (SELECT count(*) FROM demo_delivery.jobs WHERE session_id = t.id),
   'activeLeases', (SELECT count(*) FROM demo_delivery.jobs
                    WHERE session_id = t.id AND finished_at IS NULL AND lease_until > statement_timestamp())
 ) ORDER BY t.ord)
)
FROM target t
JOIN polygon.paper_sessions p ON p.id = t.id
JOIN polygon_live_activity.assignments a ON a.session_id = t.id
JOIN polygon_live_activity.stream st ON st.session_id = t.id
JOIN pg_roles writer ON writer.oid = a.writer_oid AND writer.rolname = a.writer_role
JOIN live_buy_core.heads head ON head.session_id = t.id
JOIN live_buy_core.snapshots snap ON snap.session_id = head.session_id AND snap.version = head.version;

-- Report relation and FK shapes only. A matching column is a possible filter.
-- Each global dependency still needs its own allowlist before any export.
WITH inspected AS (
 SELECT c.oid, n.nspname, c.relname
 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE c.relkind IN ('r','p')
   AND n.nspname IN ('polygon_live_activity','demo_delivery','polygon','polygon_buy',
                     'polygon_live','live_buy_core','v00_upstream')
)
SELECT jsonb_build_object(
 'relations', (SELECT jsonb_agg(jsonb_build_object(
    'relation', nspname || '.' || relname,
    'sessionKey', EXISTS (SELECT FROM pg_attribute a WHERE a.attrelid = i.oid
                          AND a.attname = 'session_id' AND a.atttypid = 'uuid'::regtype
                          AND NOT a.attisdropped)
 ) ORDER BY nspname, relname) FROM inspected i),
 'foreignKeys', (SELECT jsonb_agg(jsonb_build_object(
    'source', i.nspname || '.' || i.relname,
    'target', c.confrelid::regclass::text,
    'definition', pg_get_constraintdef(c.oid)
 ) ORDER BY i.nspname, i.relname, c.conname)
 FROM inspected i JOIN pg_constraint c ON c.conrelid = i.oid AND c.contype = 'f')
);
ROLLBACK;
