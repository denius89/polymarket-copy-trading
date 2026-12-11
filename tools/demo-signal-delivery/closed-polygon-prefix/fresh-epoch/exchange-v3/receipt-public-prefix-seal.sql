-- Carry verified historical public rows through the existing closed book seal.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='55s';

DO $scope$
BEGIN
 IF session_user<>'postgres'
 OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
 OR to_regprocedure('polygon_buy.pair_live_checked_apply_certified_once(uuid,text,bigint)') IS NULL
 OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_window)
 OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_pin)
 OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
 OR EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database() AND usename<>'postgres')
 OR EXISTS(SELECT FROM live_buy_core.closed_book_history_seal)
 OR EXISTS(SELECT FROM live_buy_core.closed_book_history_attempt)
 THEN RAISE EXCEPTION 'Expected the isolated and idle ExchangeV3 writer'; END IF;
END $scope$;

DO $preimage$
BEGIN
 IF EXISTS(SELECT FROM (VALUES
    ('live_buy_core.closed_book_seal(uuid,bigint,uuid,bigint)'::regprocedure,'19b089d1ad59e5bc053607b51f22e51670d93e7d49d7c10bff7cb58890a7df96'),
    ('live_buy_core.closed_book_begin(uuid,bigint,uuid,jsonb)'::regprocedure,'021577b287bbaf256ae039075e715dfa0e103c02a3e9fb91e7313ee33c82a2d9'),
    ('live_buy_core.closed_book_finish(uuid)'::regprocedure,'8ea8d5147b220babe9886e59760bbadc0c1e95401cba3bb58a4e43c7539554f6'),
    ('live_buy_core.closed_book_validation_environment()'::regprocedure,'13758cb6599e16a289038a8042da1bb7d73a833840b7a33bdcf6cdc4ae4dbab2'),
    ('live_buy_core.closed_book_history_invalidate()'::regprocedure,'3d158a40d78ce8eb4239a77ebad1841451352af2763d5bc524044e6f0f49424a'),
    ('polygon_buy.session_valid(uuid)'::regprocedure,'1dde118e8d77c9975409e75a132044e89bc3708b3e64fec56c751da28dc76d6f'),
    ('polygon_buy.expected_snapshot(uuid,bigint)'::regprocedure,'f1a69be204a3322b18a73f9f05f5709b943e7a14103942d69c79cf7c0139ed39'),
    ('polygon.immutable_row()'::regprocedure,'c2ee22d2e7baf72255211e0909e625120851126e711f517ce00880815ae85778')
 ) pinned(oid,expected) JOIN pg_proc f ON f.oid=pinned.oid
 WHERE encode(sha256(convert_to(f.prosrc,'UTF8')),'hex') IS DISTINCT FROM pinned.expected)
 OR (SELECT count(*) FROM pg_trigger t WHERE t.tgrelid IN (
       'polygon.session_snapshots'::regclass,'polygon_buy.snapshot_links'::regclass,'polygon_buy.ledger_index'::regclass)
     AND t.tgname='immutable_history' AND t.tgtype=27 AND t.tgenabled='O'
     AND NOT t.tgisinternal AND t.tgfoid='polygon.immutable_row()'::regprocedure)<>3
 OR live_buy_core.closed_book_validation_environment() IS NULL
 OR current_setting('session_replication_role')<>'origin'
 THEN RAISE EXCEPTION 'Public positions or sealed history guards changed'; END IF;
END $preimage$;

ALTER TABLE live_buy_core.closed_book_history_seal
 ADD COLUMN public_projection bytea NOT NULL CHECK(octet_length(public_projection)=32);
ALTER TABLE live_buy_core.closed_book_history_attempt
 ADD COLUMN public_projection bytea NOT NULL CHECK(octet_length(public_projection)=32);

CREATE FUNCTION polygon_buy.closed_public_prefix_digest(sid uuid, prior_version bigint) RETURNS bytea
LANGUAGE sql STABLE STRICT SET search_path=pg_catalog AS $digest$
 SELECT sha256(convert_to(jsonb_build_array(
    (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.version) FROM polygon.session_snapshots s
      WHERE s.session_id=$1 AND s.version<=$2),
    (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.version) FROM polygon_buy.snapshot_links l
      WHERE l.session_id=$1 AND l.version<=$2),
    (SELECT jsonb_agg(to_jsonb(i) ORDER BY i.sequence) FROM polygon_buy.ledger_index i
      WHERE i.session_id=$1 AND i.sequence<=$2)
 )::text,'UTF8'));
$digest$;
ALTER FUNCTION polygon_buy.closed_public_prefix_digest(uuid,bigint) OWNER TO polygon_owner;
REVOKE ALL ON FUNCTION polygon_buy.closed_public_prefix_digest(uuid,bigint) FROM PUBLIC,polygon_executor;

DO $compile$
DECLARE def text; patch record;
BEGIN
 def:=pg_get_functiondef('live_buy_core.closed_book_seal(uuid,bigint,uuid,bigint)'::regprocedure);
 FOR patch IN SELECT * FROM (VALUES
   ($seal_check_before$ IF version IS DISTINCT FROM expected OR environment IS NULL
  OR polygon_buy.session_valid(sid) IS DISTINCT FROM true OR polygon_buy.command_valid(sid) IS DISTINCT FROM true$seal_check_before$,
    $seal_check_after$ IF version IS DISTINCT FROM expected OR environment IS NULL
  OR EXISTS(SELECT FROM live_buy_core.closed_book_history_attempt x
            WHERE (x.tx,x.sid)=(pg_current_xact_id_if_assigned(),closed_book_seal.sid))
  OR polygon_buy.session_valid(sid) IS DISTINCT FROM true OR polygon_buy.command_valid(sid) IS DISTINCT FROM true$seal_check_after$),
   ($seal_values_before$environment,live_buy_core.closed_book_command_hash(sid,NULL,NULL),prepared_day,prepared_state)$seal_values_before$,
    $seal_values_after$environment,live_buy_core.closed_book_command_hash(sid,NULL,NULL),prepared_day,prepared_state,
   polygon_buy.closed_public_prefix_digest(sid,version))$seal_values_after$),
   ($seal_update_before$reserve_day=EXCLUDED.reserve_day,reserve_state=EXCLUDED.reserve_state;$seal_update_before$,
    $seal_update_after$reserve_day=EXCLUDED.reserve_day,reserve_state=EXCLUDED.reserve_state,
     public_projection=EXCLUDED.public_projection;$seal_update_after$)
 ) edits(needle,replacement)
 LOOP
  IF cardinality(string_to_array(def,patch.needle))<>2
  THEN RAISE EXCEPTION 'Unexpected pre-book seal insertion'; END IF;
  def:=replace(def,patch.needle,patch.replacement);
 END LOOP;
 EXECUTE def;

 def:=pg_get_functiondef('live_buy_core.closed_book_begin(uuid,bigint,uuid,jsonb)'::regprocedure);
 FOR patch IN SELECT * FROM (VALUES
   ($begin_prefix_before$   OR seal.commands IS DISTINCT FROM live_buy_core.closed_book_command_hash(sid,NULL,NULL)$begin_prefix_before$,
    $begin_prefix_after$   OR seal.commands IS DISTINCT FROM live_buy_core.closed_book_command_hash(sid,NULL,NULL)
   OR seal.public_projection IS DISTINCT FROM polygon_buy.closed_public_prefix_digest(sid,version)$begin_prefix_after$),
   ($begin_marker_before$seal.positions,iid,rc,sc,seal.commands);$begin_marker_before$,
    $begin_marker_after$seal.positions,iid,rc,sc,seal.commands,seal.public_projection);$begin_marker_after$)
 ) edits(needle,replacement)
 LOOP
  IF cardinality(string_to_array(def,patch.needle))<>2
  THEN RAISE EXCEPTION 'Unexpected locked financial marker'; END IF;
  def:=replace(def,patch.needle,patch.replacement);
 END LOOP;
 EXECUTE def;

 def:=pg_get_functiondef('polygon_buy.session_valid(uuid)'::regprocedure);
 FOR patch IN SELECT * FROM (VALUES
   ($read_decl_before$release polygon_live_activity.release_record;$read_decl_before$,
    $read_decl_after$release polygon_live_activity.release_record; public_prior bigint;$read_decl_after$),
   ($read_loop_before$ FOR sn IN SELECT * FROM polygon.session_snapshots WHERE session_id=sid AND version>1 LOOP$read_loop_before$,
    $read_loop_after$ -- Only the transaction that verified the exact old prefix while locking
 -- this account can validate its two appended versions as a tail.
 SELECT x.prior INTO public_prior FROM live_buy_core.closed_book_history_attempt x
 WHERE (x.tx,x.sid)=(pg_current_xact_id_if_assigned(),session_valid.sid)
   AND h=x.prior+2 AND x.public_projection IS NOT NULL
   AND current_setting('transaction_isolation')='serializable'
   AND current_setting('session_replication_role')='origin';
 FOR sn IN SELECT * FROM polygon.session_snapshots WHERE session_id=sid AND version>coalesce(public_prior,1) LOOP$read_loop_after$)
 ) edits(needle,replacement)
 LOOP
  IF cardinality(string_to_array(def,patch.needle))<>2
  THEN RAISE EXCEPTION 'Unexpected composed public validation'; END IF;
  def:=replace(def,patch.needle,patch.replacement);
 END LOOP;
 EXECUTE def;
END $compile$;

DO $revalidate$
DECLARE s uuid;
BEGIN
 PERFORM polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
 FOR s IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
  IF polygon_prefix_replay.refresh(s) IS DISTINCT FROM true
    OR polygon_buy.session_valid(s) IS DISTINCT FROM true OR polygon_buy.command_valid(s) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'Composed history did not revalidate'; END IF;
 END LOOP;
END $revalidate$;
\if :apply
COMMIT;
\else
ROLLBACK;
\endif
