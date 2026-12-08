REVOKE ALL ON FUNCTION polygon_pair_activity.read_confirmed(uuid,uuid) FROM PUBLIC;
GRANT USAGE ON SCHEMA polygon_pair_activity TO polygon_pair_activity_reader;
GRANT EXECUTE ON FUNCTION polygon_pair_activity.read_confirmed(uuid,uuid) TO polygon_pair_activity_reader;

CREATE VIEW polygon_pair_activity.reader_acl AS
SELECT NOT EXISTS(SELECT FROM pg_auth_members m JOIN pg_roles r ON r.oid=m.member
   WHERE r.rolname='polygon_pair_activity_reader')
 AND NOT EXISTS (
   SELECT FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
   WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname !~ '^pg_toast'
     AND has_schema_privilege('polygon_pair_activity_reader',n.oid,'USAGE')
     AND has_function_privilege('polygon_pair_activity_reader',p.oid,'EXECUTE')
     AND p.oid<>'polygon_pair_activity.read_confirmed(uuid,uuid)'::regprocedure
 )
 AND NOT EXISTS (
   SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
   WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname !~ '^pg_toast'
     AND c.relkind IN ('r','p','v','m','f')
     AND has_schema_privilege('polygon_pair_activity_reader',n.oid,'USAGE')
     AND (has_table_privilege('polygon_pair_activity_reader',c.oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
        OR has_any_column_privilege('polygon_pair_activity_reader',c.oid,'SELECT,INSERT,UPDATE,REFERENCES'))
 )
 AND NOT EXISTS (
   SELECT FROM pg_namespace n WHERE has_schema_privilege('polygon_pair_activity_reader',n.oid,'CREATE')
 )
 AND EXISTS (
   SELECT FROM pg_roles WHERE rolname='polygon_pair_activity_reader'
     AND NOT (rolsuper OR rolinherit OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)
 ) AS valid;
REVOKE ALL ON TABLE polygon_pair_activity.reader_acl FROM PUBLIC;
DO $acl$
BEGIN
 IF (SELECT valid FROM polygon_pair_activity.reader_acl) IS DISTINCT FROM true THEN
   RAISE EXCEPTION 'Reader has ambient application privileges' USING ERRCODE='42501';
 END IF;
END $acl$;
COMMIT;
