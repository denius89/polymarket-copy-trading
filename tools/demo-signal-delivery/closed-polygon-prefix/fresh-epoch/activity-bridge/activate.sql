-- Apply only after the private peer mapping has been installed and reloaded.
-- psql vars: dedicated_system_id, peer_system_user
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path=pg_catalog;
SELECT set_config('polygon_pair_activity.expected_system', :'dedicated_system_id', true) AS bound_system,
       set_config('polygon_pair_activity.peer_user', :'peer_system_user', true) AS bound_user \gset
DO $guard$
BEGIN
 IF session_user<>'postgres' OR current_user<>'postgres'
   OR polygon_prefix_replay.dedicated_scope_valid(current_setting('polygon_pair_activity.expected_system')) IS DISTINCT FROM true
   OR (SELECT valid FROM polygon_pair_activity.reader_acl) IS DISTINCT FROM true
   OR current_setting('unix_socket_permissions')<>'0700'
   OR NOT ('/var/lib/postgresql/data/dedicated_socket'=ANY(
       regexp_split_to_array(current_setting('unix_socket_directories'), '[[:space:]]*,[[:space:]]*')))
   OR NOT ('/var/lib/postgresql/data/activity_socket'=ANY(
       regexp_split_to_array(current_setting('unix_socket_directories'), '[[:space:]]*,[[:space:]]*')))
   OR current_setting('polygon_pair_activity.peer_user') !~ '^[a-z_][a-z0-9_-]{0,30}$'
   OR NOT EXISTS (
      SELECT FROM pg_hba_file_rules
      WHERE type='local' AND database=ARRAY['shadow_v00'] AND user_name=ARRAY['polygon_pair_activity_reader']
        AND auth_method='peer' AND 'map=polygon_pair_activity'=ANY(options) AND error IS NULL)
   OR (SELECT count(*) FROM pg_ident_file_mappings
       WHERE map_name='polygon_pair_activity' AND pg_username='polygon_pair_activity_reader' AND error IS NULL)<>1
   OR NOT EXISTS(SELECT FROM pg_ident_file_mappings
       WHERE map_name='polygon_pair_activity' AND pg_username='polygon_pair_activity_reader'
         AND sys_name=current_setting('polygon_pair_activity.peer_user') AND error IS NULL)
   OR EXISTS(SELECT FROM pg_hba_file_rules WHERE error IS NOT NULL
       OR (type LIKE 'host%' AND auth_method IS DISTINCT FROM 'reject'))
   OR EXISTS(SELECT FROM pg_ident_file_mappings WHERE error IS NOT NULL)
   OR EXISTS(SELECT FROM pg_authid WHERE rolname='polygon_pair_activity_reader' AND rolpassword IS NOT NULL)
 THEN RAISE EXCEPTION 'Dedicated Unix peer activation guard failed' USING ERRCODE='42501'; END IF;
END $guard$;
ALTER ROLE polygon_pair_activity_reader LOGIN;
COMMIT;
