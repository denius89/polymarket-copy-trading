-- Certify command inputs before the book and check only the two new commands.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='55s';

DO $scope$
BEGIN
 IF session_user<>'postgres'
  OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
  OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_window)
  OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
  OR (SELECT count(*) FROM polygon_prefix_replay.sessions x
      WHERE x.certificate=polygon_prefix_replay.current_stamp(x.sid))<>2
 THEN RAISE EXCEPTION 'Expected the sealed two-session validation database'; END IF;
END $scope$;

-- Limit all source reads to the command prefix belonging to this one demo.
-- The new issuer quote is intentionally outside this set until its commands
-- exist, and the two expected new command IDs are then excluded explicitly.
CREATE FUNCTION live_buy_core.closed_book_command_hash(target uuid,rc uuid,sc uuid) RETURNS bytea
 LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $digest$
 WITH commands AS MATERIALIZED (
   SELECT c.* FROM polygon_buy.commands c
   WHERE c.session_id=target AND c.command_id IS DISTINCT FROM rc AND c.command_id IS DISTINCT FROM sc
 ), intents AS MATERIALIZED (
   SELECT DISTINCT i.id,i.observation_id,i.pair_live_signal_id
   FROM commands c JOIN live_buy_core.receipts r USING(session_id,command_id)
   JOIN live_buy_core.intents i ON (i.session_id,i.id)=(r.session_id,r.intent_id)
 ), admissions AS MATERIALIZED (
   SELECT a.* FROM polygon_buy.admissions a WHERE a.session_id=target
    AND (a.id IN(SELECT c.admission_id FROM commands c)
      OR a.request->>'observationId' IN(SELECT i.observation_id::text FROM intents i))
 ), source_rows AS MATERIALIZED (
   SELECT f.* FROM demo_delivery.pair_live_sources f JOIN intents i
    ON (f.signal_id,f.observation_id)=(i.pair_live_signal_id,i.observation_id)
   WHERE f.session_id=target
 ), historic_signals AS MATERIALIZED (
   SELECT s.* FROM demo_delivery.signals s WHERE s.id IN(SELECT f.signal_id FROM source_rows f)
 ), epochs AS MATERIALIZED (
   SELECT x.* FROM polygon_prefix_replay.fresh_epoch_signals x
   WHERE x.signal_id IN(SELECT s.id FROM historic_signals s)
 ), observations AS MATERIALIZED (
   SELECT o.* FROM polygon_live_activity.observations o WHERE o.session_id=target
   AND (o.id IN(SELECT i.observation_id FROM intents i)
     OR EXISTS(SELECT FROM source_rows f WHERE (o.transaction_hash,o.log_index)=
              (f.raw_log->>'transactionHash',(f.raw_log->>'logIndex')::numeric)))
 ), prior(kind,item) AS (
   SELECT 'command',to_jsonb(x) FROM commands x
   UNION ALL SELECT 'admission',to_jsonb(x) FROM admissions x
   UNION ALL SELECT 'quote',to_jsonb(x) FROM polygon_buy.verified_quotes x WHERE x.session_id=target
     AND (x.reserve_id IN(SELECT a.id FROM admissions a) OR x.settle_id IN(SELECT a.id FROM admissions a)
      OR x.quote->>'observationId' IN(SELECT i.observation_id::text FROM intents i))
   UNION ALL SELECT 'binding',to_jsonb(x) FROM polygon_buy.bindings x WHERE x.session_id=target
   UNION ALL SELECT 'settings',to_jsonb(x) FROM polygon.settings_revisions x WHERE x.session_id=target
   UNION ALL SELECT 'assignment',to_jsonb(x) FROM polygon_live_activity.assignments x WHERE x.session_id=target
   UNION ALL SELECT 'observation',to_jsonb(x) FROM observations x
   UNION ALL SELECT 'decision',to_jsonb(x) FROM polygon_live_activity.decisions x WHERE x.session_id=target
     AND x.observation_id IN(SELECT o.id FROM observations o)
   UNION ALL SELECT 'source',to_jsonb(x) FROM source_rows x
   UNION ALL SELECT 'signal',to_jsonb(x) FROM historic_signals x
   UNION ALL SELECT 'job',to_jsonb(x) FROM demo_delivery.jobs x WHERE x.session_id=target
     AND x.signal_id IN(SELECT s.id FROM historic_signals s)
   UNION ALL SELECT 'epoch-event',to_jsonb(x) FROM epochs x
   UNION ALL SELECT 'epoch-setup',to_jsonb(x) FROM polygon_prefix_replay.fresh_source_epochs x
     WHERE x.id IN(SELECT e.epoch_id FROM epochs e)
   UNION ALL SELECT 'epoch-setting',to_jsonb(x) FROM polygon_prefix_replay.fresh_epoch_installation x WHERE EXISTS(SELECT FROM epochs)
   UNION ALL SELECT 'epoch-header',to_jsonb(x) FROM polygon_prefix_replay.fresh_epoch_headers x
     WHERE (x.epoch_id,x.height) IN(SELECT e.epoch_id,e.height FROM epochs e)
   UNION ALL SELECT 'epoch-tip',to_jsonb(x) FROM demo_delivery.fresh_polygon_cursors x
     WHERE (x.wallet,x.run_id) IN(SELECT e.wallet,e.source_run FROM epochs e)
   UNION ALL SELECT 'block',to_jsonb(f)
     FROM historic_signals s LEFT JOIN epochs e ON e.signal_id=s.id
     JOIN polygon_live_activity.assignments a ON a.session_id=target
     JOIN LATERAL (
       SELECT b.* FROM demo_delivery.fresh_polygon_blocks b WHERE (b.wallet,b.run_id,b.height)=
          (a.owner_address,coalesce(e.source_run,a.run_id),(s.payload#>>'{header,number}')::bigint)
       OFFSET 0
     ) f ON true
 )
 SELECT sha256(convert_to(coalesce(jsonb_agg(jsonb_build_array(kind,item) ORDER BY kind COLLATE "C",item)::text,'[]'),'UTF8'))
 FROM prior
 WHERE target IN ('2d3c94e5-31f0-42fb-a93e-0b822f602cc1'::uuid,'a43fb6ea-3855-4dc2-a43e-dfabad9887f1'::uuid)
$digest$;
REVOKE ALL ON FUNCTION live_buy_core.closed_book_command_hash(uuid,uuid,uuid) FROM PUBLIC,polygon_executor;
GRANT EXECUTE ON FUNCTION live_buy_core.closed_book_command_hash(uuid,uuid,uuid) TO polygon_owner;

SET LOCAL ROLE polygon_owner;
-- No prior certificate may be silently carried across a change in its shape.
DELETE FROM live_buy_core.closed_book_history_seal;
ALTER TABLE live_buy_core.closed_book_history_seal ADD COLUMN commands bytea NOT NULL;
ALTER TABLE live_buy_core.closed_book_history_attempt ADD COLUMN commands bytea NOT NULL;

DO $compile$
DECLARE source text; tail text; definition text;
 entry regprocedure:='polygon_buy.command_valid(uuid)'::regprocedure;
 needle text:='FOR c IN SELECT * FROM polygon_buy.commands WHERE session_id=sid LOOP';
BEGIN
 SELECT prosrc INTO STRICT source FROM pg_proc WHERE oid=entry AND proowner='polygon_owner'::regrole AND NOT prosecdef;
 IF encode(sha256(convert_to(source,'UTF8')),'hex')<>'448d59e96fce9f91c6e1e18fb79c725e07de08c81ce2dd910e728196ae95f2ac'
    OR cardinality(string_to_array(source,needle))<>2
 THEN RAISE EXCEPTION 'Unexpected composed command verifier'; END IF;
 tail:=replace(source,needle,'FOR c IN SELECT x.* FROM polygon_buy.commands x JOIN live_buy_core.receipts rr USING(session_id,command_id) WHERE x.session_id=sid AND rr.version>prior LOOP');
 EXECUTE format('CREATE FUNCTION polygon_buy.closed_book_command_tail(sid uuid,prior bigint)
    RETURNS boolean LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS %L',tail);
 EXECUTE replace(pg_get_functiondef(entry),'FUNCTION polygon_buy.command_valid(', 'FUNCTION polygon_buy.closed_book_command_full(');
 definition:=pg_get_functiondef('live_buy_core.closed_book_seal(uuid,bigint,uuid,bigint)'::regprocedure);
 needle:='live_buy_core.closed_book_positions_hash(sid),environment)';
 IF cardinality(string_to_array(definition,needle))<>2
 THEN RAISE EXCEPTION 'Unexpected closed pre-book seal'; END IF;
 definition:=replace(definition,needle,'live_buy_core.closed_book_positions_hash(sid),environment,live_buy_core.closed_book_command_hash(sid,NULL,NULL))');
 EXECUTE replace(definition,'positions=EXCLUDED.positions,environment=EXCLUDED.environment;',
                    'positions=EXCLUDED.positions,environment=EXCLUDED.environment,commands=EXCLUDED.commands;');
 definition:=pg_get_functiondef('live_buy_core.closed_book_begin(uuid,bigint,uuid,jsonb)'::regprocedure);
 needle:='seal.history,seal.positions,iid,rc,sc);';
 IF cardinality(string_to_array(definition,needle))<>2
 THEN RAISE EXCEPTION 'Unexpected closed financial attempt'; END IF;
 EXECUTE replace(definition,needle,'seal.history,seal.positions,iid,rc,sc,seal.commands);');
END $compile$;

CREATE OR REPLACE FUNCTION polygon_buy.command_valid(sid uuid) RETURNS boolean
 LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $verify$
DECLARE a live_buy_core.closed_book_history_attempt; version bigint;
BEGIN
 SELECT * INTO a FROM live_buy_core.closed_book_history_attempt x
 WHERE (x.tx,x.sid)=(pg_current_xact_id_if_assigned(),command_valid.sid);
 IF NOT FOUND THEN RETURN polygon_buy.closed_book_command_full(sid); END IF;
 SELECT h.version INTO STRICT version FROM live_buy_core.heads h WHERE h.session_id=sid;
 IF version=a.prior THEN
  RETURN (a.commands=live_buy_core.closed_book_command_hash(sid,NULL,NULL)) IS TRUE;
 END IF;
 RETURN (version=a.prior+2
    AND a.commands=live_buy_core.closed_book_command_hash(sid,a.reserve_id,a.settle_id)
    AND polygon_buy.closed_book_command_tail(sid,a.prior)) IS TRUE;
END $verify$;
REVOKE ALL ON FUNCTION polygon_buy.closed_book_command_full(uuid),polygon_buy.closed_book_command_tail(uuid,bigint)
 FROM PUBLIC,polygon_executor;
RESET ROLE;

\if :apply
DO $revalidate$
DECLARE s uuid;
BEGIN
 PERFORM polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
 FOR s IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
  IF polygon_prefix_replay.refresh(s) IS DISTINCT FROM true
    OR live_buy_core.valid(s) IS DISTINCT FROM true OR polygon_buy.command_valid(s) IS DISTINCT FROM true
    OR live_buy_core.closed_book_command_hash(s,NULL,NULL) IS NULL
  THEN RAISE EXCEPTION 'Unchanged history did not revalidate'; END IF;
 END LOOP;
END $revalidate$;
COMMIT;
\else
ROLLBACK;
\endif
