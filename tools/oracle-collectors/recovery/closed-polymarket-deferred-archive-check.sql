-- Correct the deferred append check only on an identified, unarmed V5 replay.
-- Run with psql -v target_system_identifier=<system identifier of the new clone>.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SELECT set_config('cct.deferred_archive_target', :'target_system_identifier', true) AS target_pin \gset

DO $repair$
DECLARE
  target constant text := current_setting('cct.deferred_archive_target');
  old_digest constant text := 'e2166d373e1aa166d5bfb34a181cf966736174eca6f80ed5c2a50ef0510b7637';
  new_digest constant text := '096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69';
  installed_digest text;
  checker pg_proc;
BEGIN
  IF session_user <> 'postgres' OR current_database() <> 'shadow_v00'
    OR target !~ '^[0-9]{1,20}$' OR target = '7704424041942994981'
    OR polygon_prefix_replay.dedicated_scope_valid(target) IS DISTINCT FROM true
    OR (SELECT count(*) FROM polygon.paper_sessions) <> 2
    OR EXISTS (SELECT FROM polygon_prefix_replay.dedicated_signal_window)
    OR EXISTS (SELECT FROM pg_roles WHERE rolcanlogin AND rolname <> 'postgres')
  THEN RAISE EXCEPTION 'Expected the pinned, unarmed two-session replay'; END IF;

  SELECT * INTO STRICT checker FROM pg_proc
  WHERE oid = 'polygon_prefix_replay.require_finished_append()'::regprocedure;
  SELECT rule_digest INTO STRICT installed_digest FROM polygon_prefix_replay.rules WHERE singleton FOR UPDATE;
  IF pg_get_userbyid(checker.proowner) <> 'postgres'
    OR checker.proconfig IS DISTINCT FROM ARRAY['search_path=pg_catalog']
    OR encode(sha256(convert_to(checker.prosrc,'UTF8')),'hex')
      <> 'baf969be4827bb3cf67b05a32214f9babd2e008e3b161d410e304fef8662019e'
  THEN RAISE EXCEPTION 'Unexpected deferred append check'; END IF;

  IF NOT checker.prosecdef AND installed_digest = old_digest THEN
    ALTER FUNCTION polygon_prefix_replay.require_finished_append() SECURITY DEFINER;
    REVOKE ALL ON FUNCTION polygon_prefix_replay.require_finished_append() FROM PUBLIC;
    UPDATE polygon_prefix_replay.rules SET rule_digest = new_digest WHERE singleton AND NOT approved;
    IF NOT FOUND THEN RAISE EXCEPTION 'Previous archive approval did not clear'; END IF;
  ELSIF NOT checker.prosecdef OR installed_digest <> new_digest THEN
    RAISE EXCEPTION 'Unexpected archive rule fingerprint';
  END IF;

  IF EXISTS (SELECT FROM polygon_live_activity.assignments a WHERE
    has_table_privilege(a.writer_role,'polygon_prefix_replay.append_pending','SELECT')
    OR has_function_privilege(a.writer_role,'polygon_prefix_replay.require_finished_append()','EXECUTE'))
  THEN RAISE EXCEPTION 'Archive writers must have no direct access to the private check'; END IF;
END
$repair$;
COMMIT;
