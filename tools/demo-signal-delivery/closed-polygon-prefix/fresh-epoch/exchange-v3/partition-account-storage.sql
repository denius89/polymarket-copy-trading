-- Only for the existing, closed two-session PostgreSQL clone.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='100s';

DO $scope$
BEGIN
 IF session_user<>'postgres'
 OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
 OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_window)
 OR EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database() AND pid<>pg_backend_pid())
 OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
 OR (SELECT count(*) FROM polygon_prefix_replay.dedicated_closed_pin_receipts WHERE signal_id=56643)<>1
 OR (SELECT encode(sha256(convert_to(jsonb_agg(live_buy_core.read_state(id) ORDER BY id)::text,'UTF8')),'hex')
     FROM polygon.paper_sessions)<>'c59ea5ce898718bfc576f05f2f0278cf3708567c6acba5aff3e1b438eadd7386'
 THEN RAISE EXCEPTION 'Unexpected closed account migration scope'; END IF;
END $scope$;

CREATE SCHEMA closed_account_previous;
REVOKE ALL ON SCHEMA closed_account_previous FROM PUBLIC;
CREATE TEMP TABLE layout(ns text, tab text, key text, oid oid, PRIMARY KEY(ns,tab)) ON COMMIT DROP;
INSERT INTO layout(ns,tab,key) VALUES
 ('live_buy_core','intents','session_id'),
 ('live_buy_core','executions','session_id'),
 ('live_buy_core','fills','session_id'),
 ('live_buy_core','lots','session_id'),
 ('live_buy_core','reservation_events','session_id'),
 ('live_buy_core','journal_entries','session_id'),
 ('live_buy_core','receipts','session_id'),
 ('live_buy_core','audit','session_id'),
 ('live_buy_core','outbox','session_id'),
 ('live_buy_core','snapshots','session_id'),
 ('live_buy_core','heads','session_id'),
 ('live_buy_core','positions','session_id'),
 ('live_buy_core','closed_book_history_attempt','sid'),
 ('polygon_buy','admissions','session_id'),
 ('polygon_buy','commands','session_id'),
 ('polygon_buy','ledger_index','session_id'),
 ('polygon_buy','snapshot_links','session_id'),
 ('polygon_buy','verified_quotes','session_id'),
 ('polygon','session_snapshots','session_id'),
 ('polygon_prefix_replay','issued_leases','sid'),
 ('demo_delivery','jobs','session_id'),
 ('demo_delivery','pair_live_sources','session_id'),
 ('demo_delivery','pair_live_claim_checks','session_id');
UPDATE pg_temp.layout SET oid=to_regclass(format('%I.%I',ns,tab));
DO $catalog$
BEGIN
 IF EXISTS(SELECT FROM pg_temp.layout x LEFT JOIN pg_class c USING(oid)
   WHERE c.relkind IS DISTINCT FROM 'r' OR c.relrowsecurity OR c.relforcerowsecurity
     OR NOT EXISTS(SELECT FROM pg_attribute a WHERE a.attrelid=x.oid AND a.attname=x.key
                   AND a.atttypid='uuid'::regtype AND a.attnotnull AND NOT a.attisdropped))
 OR EXISTS(SELECT FROM pg_attribute a JOIN pg_temp.layout x ON x.oid=a.attrelid
           WHERE a.attacl IS NOT NULL OR a.attidentity<>'')
 OR EXISTS(SELECT FROM pg_constraint c JOIN pg_temp.layout x ON x.oid=c.conrelid
     WHERE c.contype NOT IN ('c','f','p','u','t') OR NOT c.convalidated)
 OR EXISTS(SELECT FROM pg_depend d JOIN pg_temp.layout x ON x.oid=d.refobjid
     WHERE d.refclassid='pg_class'::regclass
       AND d.classid NOT IN ('pg_class'::regclass,'pg_type'::regclass,'pg_constraint'::regclass,
                             'pg_trigger'::regclass,'pg_attrdef'::regclass))
 THEN RAISE EXCEPTION 'Unexpected partition dependency'; END IF;
END $catalog$;

CREATE TEMP TABLE original AS SELECT x.*,c.relowner, c.relacl FROM pg_temp.layout x JOIN pg_class c USING(oid);
CREATE TEMP TABLE keys AS
 SELECT x.ns,x.tab,c.conname,pg_get_constraintdef(c.oid) def,
        x.key=ANY(ARRAY(SELECT a.attname::text FROM pg_attribute a
                      WHERE a.attrelid=c.conrelid AND a.attnum=ANY(c.conkey))) scoped
 FROM pg_constraint c JOIN pg_temp.layout x ON x.oid=c.conrelid WHERE c.contype IN ('p','u');
CREATE TEMP TABLE links AS
 SELECT c.conrelid::regclass::text rel,c.conname,pg_get_constraintdef(c.oid) def
 FROM pg_constraint c WHERE c.contype='f'
 AND (c.conrelid IN(SELECT oid FROM pg_temp.layout) OR c.confrelid IN(SELECT oid FROM pg_temp.layout));
CREATE TEMP TABLE index_defs AS
 SELECT pg_get_indexdef(i.indexrelid) def FROM pg_index i JOIN pg_temp.layout x ON x.oid=i.indrelid
 WHERE NOT EXISTS(SELECT FROM pg_constraint c WHERE c.conindid=i.indexrelid AND c.conrelid=i.indrelid AND c.contype IN ('p','u','x'));
CREATE TEMP TABLE trigger_defs AS
 SELECT format('%I.%I',x.ns,x.tab) rel,t.tgname,t.tgenabled,pg_get_triggerdef(t.oid) def
 FROM pg_trigger t JOIN pg_temp.layout x ON x.oid=t.tgrelid WHERE NOT t.tgisinternal;
CREATE TEMP TABLE snapshot_fn AS
 SELECT pg_get_functiondef(oid) def FROM pg_proc
 WHERE oid='polygon_buy.expected_snapshot(uuid,bigint)'::regprocedure
 AND proowner='polygon_owner'::regrole AND proacl='{polygon_owner=X/polygon_owner}'::aclitem[];

-- Preserve the original cross-session uniqueness checks on these immutable
-- identifiers. The registry only inserts and never probes history ahead of
-- an insert. Its rows roll back with the account purchase.
CREATE TABLE polygon_buy.closed_admission_ids(id uuid PRIMARY KEY);
CREATE TABLE polygon_buy.closed_quote_ids(reserve_id uuid PRIMARY KEY,settle_id uuid UNIQUE NOT NULL);
CREATE TABLE polygon.closed_snapshot_ids(id uuid PRIMARY KEY);
REVOKE ALL ON polygon_buy.closed_admission_ids,polygon_buy.closed_quote_ids,polygon.closed_snapshot_ids FROM PUBLIC;
INSERT INTO polygon_buy.closed_admission_ids SELECT id FROM polygon_buy.admissions;
INSERT INTO polygon_buy.closed_quote_ids SELECT reserve_id,settle_id FROM polygon_buy.verified_quotes;
INSERT INTO polygon.closed_snapshot_ids SELECT id FROM polygon.session_snapshots;

DO $partitions$
DECLARE r record; g record; qualified text; previous text; differ boolean; suffix text; chosen uuid;
        input_columns text; snapshot_function text;
BEGIN
 IF (SELECT array_agg(conname::text ORDER BY conname::text) FROM pg_temp.keys WHERE NOT scoped)
   IS DISTINCT FROM ARRAY['admissions_pkey','session_snapshots_pkey','verified_quotes_reserve_id_key','verified_quotes_settle_id_key']
 THEN RAISE EXCEPTION 'Unexpected global identifier constraint'; END IF;
 SELECT def INTO STRICT snapshot_function FROM pg_temp.snapshot_fn;
 DROP FUNCTION polygon_buy.expected_snapshot(uuid,bigint) RESTRICT;
 FOR r IN SELECT * FROM pg_temp.links WHERE rel NOT IN(SELECT format('%I.%I',ns,tab) FROM pg_temp.layout) LOOP
  EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I',r.rel,r.conname);
 END LOOP;
 FOR r IN SELECT * FROM pg_temp.original ORDER BY ns,tab LOOP
  qualified:=format('%I.%I',r.ns,r.tab);
  previous:=format('closed_account_previous.%I',r.tab);
  EXECUTE format('ALTER TABLE %s SET SCHEMA closed_account_previous',qualified);
  EXECUTE format('CREATE TABLE %s (LIKE %s INCLUDING DEFAULTS INCLUDING CONSTRAINTS INCLUDING GENERATED INCLUDING STORAGE INCLUDING COMMENTS) PARTITION BY LIST (%I)',
                  qualified,previous,r.key);
  EXECUTE format('ALTER TABLE %s OWNER TO %I',qualified,r.relowner::regrole);
  FOR chosen,suffix IN VALUES ('2d3c94e5-31f0-42fb-a93e-0b822f602cc1'::uuid,'_account_a'),
                              ('a43fb6ea-3855-4dc2-a43e-dfabad9887f1'::uuid,'_account_b')
  LOOP
   EXECUTE format('CREATE TABLE %I.%I PARTITION OF %s FOR VALUES IN (%L)',r.ns,r.tab||suffix,qualified,chosen);
   EXECUTE format('ALTER TABLE %I.%I OWNER TO %I',r.ns,r.tab||suffix,r.relowner::regrole);
  END LOOP;
  SELECT string_agg(quote_ident(attname),',' ORDER BY attnum) INTO STRICT input_columns
  FROM pg_attribute WHERE attrelid=r.oid AND attnum>0 AND NOT attisdropped AND attgenerated='';
  EXECUTE format('INSERT INTO %s (%s) SELECT %s FROM %s',qualified,input_columns,input_columns,previous);
  EXECUTE format('SELECT EXISTS(TABLE %s EXCEPT ALL TABLE %s) OR EXISTS(TABLE %s EXCEPT ALL TABLE %s)',
                  qualified,previous,previous,qualified) INTO differ;
  IF differ THEN RAISE EXCEPTION 'Account rows changed in %',qualified; END IF;
  FOR g IN SELECT * FROM aclexplode(coalesce(r.relacl,acldefault('r',r.relowner))) WHERE grantee<>r.relowner LOOP
   IF g.grantor<>r.relowner THEN RAISE EXCEPTION 'Unexpected delegated table grants'; END IF;
   EXECUTE format('GRANT %s ON TABLE %s TO %s%s',g.privilege_type,qualified,
     CASE WHEN g.grantee=0 THEN 'PUBLIC' ELSE quote_ident(g.grantee::regrole::text) END,
     CASE WHEN g.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END);
  END LOOP;
 END LOOP;
 FOR r IN SELECT * FROM pg_temp.keys WHERE scoped LOOP
  EXECUTE format('ALTER TABLE %I.%I ADD CONSTRAINT %I %s',r.ns,r.tab,r.conname,r.def);
 END LOOP;
 FOR r IN SELECT * FROM pg_temp.links LOOP
  IF (r.rel,r.conname)=('polygon_buy.verified_quotes','verified_quotes_reserve_id_fkey') THEN
   IF r.def<>'FOREIGN KEY (reserve_id) REFERENCES polygon_buy.admissions(id)' THEN
    RAISE EXCEPTION 'Unexpected quote to admission link';
   END IF;
   r.def:='FOREIGN KEY (session_id, reserve_id) REFERENCES polygon_buy.admissions(session_id, id)';
  END IF;
  -- PostgreSQL allocates original-style names to its partition-internal FKs.
  -- Give each logical FK a separate name and keep its constraint definition.
  EXECUTE format('ALTER TABLE %s ADD CONSTRAINT %I %s',r.rel,
                  'closed_account_fk_'||substr(md5(r.rel||'.'||r.conname),1,16),r.def);
 END LOOP;
 FOR r IN SELECT * FROM pg_temp.index_defs LOOP EXECUTE r.def; END LOOP;
 FOR r IN SELECT * FROM pg_temp.trigger_defs LOOP
  EXECUTE r.def;
  IF r.tgenabled='A' THEN EXECUTE format('ALTER TABLE %s ENABLE ALWAYS TRIGGER %I',r.rel,r.tgname);
  ELSIF r.tgenabled<>'O' THEN RAISE EXCEPTION 'Unexpected trigger mode %',r.tgname;
  END IF;
 END LOOP;
 EXECUTE snapshot_function;
 ALTER FUNCTION polygon_buy.expected_snapshot(uuid,bigint) OWNER TO polygon_owner;
 REVOKE ALL ON FUNCTION polygon_buy.expected_snapshot(uuid,bigint) FROM PUBLIC;
 -- Remove only detached sandbox table copies after exact equality and all
 -- reconstructed constraints. RESTRICT makes surprising dependencies abort.
 FOR r IN SELECT * FROM pg_temp.links
   WHERE rel IN(SELECT format('%I.%I',ns,tab) FROM pg_temp.layout)
 LOOP
  EXECUTE format('ALTER TABLE closed_account_previous.%I DROP CONSTRAINT %I',split_part(r.rel,'.',2),r.conname);
 END LOOP;
 FOR r IN SELECT tab FROM pg_temp.original LOOP
  EXECUTE format('DROP TABLE closed_account_previous.%I RESTRICT',r.tab);
 END LOOP;
END $partitions$;
DROP SCHEMA closed_account_previous RESTRICT;

CREATE FUNCTION polygon_buy.closed_register_admission_id() RETURNS trigger
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $id$
BEGIN INSERT INTO polygon_buy.closed_admission_ids VALUES(NEW.id); RETURN NEW; END $id$;
CREATE FUNCTION polygon_buy.closed_register_quote_ids() RETURNS trigger
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $id$
BEGIN INSERT INTO polygon_buy.closed_quote_ids VALUES(NEW.reserve_id,NEW.settle_id); RETURN NEW; END $id$;
CREATE FUNCTION polygon.closed_register_snapshot_id() RETURNS trigger
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $id$
BEGIN INSERT INTO polygon.closed_snapshot_ids VALUES(NEW.id); RETURN NEW; END $id$;
REVOKE ALL ON FUNCTION polygon_buy.closed_register_admission_id(),polygon_buy.closed_register_quote_ids(),
 polygon.closed_register_snapshot_id() FROM PUBLIC;
CREATE TRIGGER closed_global_admission_id AFTER INSERT ON polygon_buy.admissions
 FOR EACH ROW EXECUTE FUNCTION polygon_buy.closed_register_admission_id();
CREATE TRIGGER closed_global_quote_ids AFTER INSERT ON polygon_buy.verified_quotes
 FOR EACH ROW EXECUTE FUNCTION polygon_buy.closed_register_quote_ids();
CREATE TRIGGER closed_global_snapshot_id AFTER INSERT ON polygon.session_snapshots
 FOR EACH ROW EXECUTE FUNCTION polygon.closed_register_snapshot_id();
ALTER TABLE polygon_buy.admissions ENABLE ALWAYS TRIGGER closed_global_admission_id;
ALTER TABLE polygon_buy.verified_quotes ENABLE ALWAYS TRIGGER closed_global_quote_ids;
ALTER TABLE polygon.session_snapshots ENABLE ALWAYS TRIGGER closed_global_snapshot_id;

DO $verify$
DECLARE r record; s uuid;
BEGIN
 FOR r IN SELECT * FROM pg_temp.layout LOOP
  EXECUTE format('ANALYZE %I.%I',r.ns,r.tab);
 END LOOP;
 PERFORM polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
 FOR s IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
  IF polygon_prefix_replay.refresh(s) IS DISTINCT FROM true
     OR live_buy_core.valid(s) IS DISTINCT FROM true OR polygon_buy.command_valid(s) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'Existing financial history did not revalidate'; END IF;
 END LOOP;
 IF (SELECT encode(sha256(convert_to(jsonb_agg(live_buy_core.read_state(id) ORDER BY id)::text,'UTF8')),'hex')
     FROM polygon.paper_sessions)<>'c59ea5ce898718bfc576f05f2f0278cf3708567c6acba5aff3e1b438eadd7386'
 THEN RAISE EXCEPTION 'Existing balances or positions changed'; END IF;
END $verify$;
SELECT count(*) partitions_with_account_keys FROM pg_temp.layout x
 WHERE (SELECT count(*) FROM pg_partition_tree(to_regclass(format('%I.%I',x.ns,x.tab))) p WHERE p.isleaf)=2;
\if :apply
COMMIT;
\else
ROLLBACK;
\endif
