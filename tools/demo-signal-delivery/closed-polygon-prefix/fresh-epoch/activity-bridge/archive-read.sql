-- Install only on the sealed two-session validation database.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='30s';
SELECT set_config('polygon_pair_activity.expected_system', :'dedicated_system_id', true) \gset

DO $guard$
BEGIN
 IF session_user<>'postgres'
   OR polygon_prefix_replay.dedicated_scope_valid(current_setting('polygon_pair_activity.expected_system')) IS DISTINCT FROM true
   OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
   OR EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database() AND usename<>'postgres')
   OR (SELECT valid FROM polygon_pair_activity.reader_acl) IS DISTINCT FROM true
   OR (SELECT count(*) FROM polygon_prefix_replay.sessions x
        WHERE x.certificate=polygon_prefix_replay.current_stamp(x.sid))<>2
   OR to_regprocedure('polygon_pair_activity.read_archive(uuid,uuid,text,integer)') IS NOT NULL
 THEN RAISE EXCEPTION 'Expected the sealed dedicated activity reader' USING ERRCODE='42501'; END IF;
END $guard$;

CREATE FUNCTION polygon_pair_activity.read_archive(owner_id uuid, sid uuid, cursor_text text, page_limit integer)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $archive$
DECLARE
 p_sid ALIAS FOR $2;
 s polygon.paper_sessions;
 a polygon_live_activity.assignments;
 st polygon_live_activity.stream;
 after_seq bigint;
 items jsonb;
 next_seq bigint;
 n bigint;
BEGIN
 IF session_user<>'polygon_pair_activity_reader' OR current_setting('transaction_isolation')<>'serializable'
   OR current_setting('transaction_read_only')<>'on' OR inet_server_addr() IS NOT NULL
 THEN RETURN polygon.err('ACCESS_DENIED',403); END IF;
 SELECT p.* INTO s FROM polygon.paper_sessions p JOIN polygon.venues v ON v.id=p.venue_id
   WHERE (p.id,p.user_id)=(p_sid,owner_id) AND v.code='polymarket'
     AND p.id IN ('2d3c94e5-31f0-42fb-a93e-0b822f602cc1'::uuid,'a43fb6ea-3855-4dc2-a43e-dfabad9887f1'::uuid);
 IF NOT FOUND THEN RETURN polygon.err('RESOURCE_NOT_FOUND',404); END IF;
 IF page_limit IS NULL OR page_limit NOT BETWEEN 1 AND 50 OR cursor_text IS NULL
   OR (cursor_text<>'latest' AND (cursor_text !~ '^(0|[1-9][0-9]{0,18})$'
     OR pg_input_is_valid(cursor_text,'bigint') IS DISTINCT FROM true))
 THEN RETURN polygon.err('INVALID_REQUEST',400); END IF;

 -- The full archive validation already sealed this precise revision. Read its
 -- certificate and rows in one snapshot, which needs no writer-side locks.
 IF NOT EXISTS(SELECT FROM polygon_prefix_replay.sessions x
       WHERE x.sid=p_sid AND x.certificate=polygon_prefix_replay.current_stamp(p_sid))
 THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
 SELECT * INTO a FROM polygon_live_activity.assignments WHERE session_id=p_sid;
 SELECT * INTO st FROM polygon_live_activity.stream WHERE session_id=p_sid;
 IF a.session_id IS NULL OR st.session_id IS NULL OR st.high_watermark IS NULL
 THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
 after_seq:=CASE WHEN cursor_text='latest' THEN GREATEST(0,st.high_watermark-page_limit) ELSE cursor_text::bigint END;
 IF after_seq>st.high_watermark THEN RETURN polygon.err('INVALID_REQUEST',400); END IF;

 SELECT COALESCE(jsonb_agg(p.body ORDER BY p.sequence),'[]'),COALESCE(max(p.sequence),after_seq),count(*)
 INTO items,next_seq,n FROM (
   SELECT ob.sequence,polygon_buy.item(ob,d) AS body
   FROM polygon_live_activity.observations ob
   JOIN polygon_live_activity.decisions d
     ON (d.session_id,d.observation_id,d.sequence)=(ob.session_id,ob.id,ob.sequence)
   WHERE ob.session_id=p_sid AND ob.sequence>after_seq AND ob.sequence<=st.high_watermark
   ORDER BY ob.sequence LIMIT page_limit
 ) p;
 IF n<>LEAST(st.high_watermark-after_seq,page_limit) OR next_seq<>after_seq+n
 THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
 RETURN jsonb_build_object('http',200,'schemaVersion','live-buy-activity-v1',
   'binding',jsonb_build_object('streamId',a.stream_id,'venueCode','polymarket','catalogSourceId',a.source_id,
     'traderId',a.trader_id,'traderRevisionId',a.revision_id,'externalTraderId',a.owner_address,'bindingRevision',a.binding_revision::text),
   'observation',jsonb_build_object('status',st.status,'armedAt',v00_session.utc(st.armed_at),
     'lastObservedAt',CASE WHEN st.last_observed_at IS NOT NULL THEN v00_session.utc(st.last_observed_at) END,
     'completeness','unproven','coverageGap',(SELECT jsonb_build_object('chainId',b.chain_id,
       'afterBlock',b.previous_checkpoint->>'number','throughBlock',b.block_number::text)
       FROM polygon_buy.personal_start_blocks b JOIN polygon_buy.segment_starts g USING(session_id) WHERE b.session_id=p_sid)),
   'items',items,'page',jsonb_build_object('afterSequence',after_seq::text,'nextAfterSequence',next_seq::text,
     'highWatermark',st.high_watermark::text,'hasMore',next_seq<st.high_watermark),
   'session',CASE WHEN s.version>1 AND EXISTS(SELECT FROM polygon_buy.bindings WHERE session_id=p_sid)
     THEN polygon_buy.body(p_sid) ELSE polygon.session_body(s) END);
END $archive$;
REVOKE ALL ON FUNCTION polygon_pair_activity.read_archive(uuid,uuid,text,integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION polygon_pair_activity.read_archive(uuid,uuid,text,integer) TO polygon_pair_activity_reader;

DO $allow_pair$
DECLARE source text;
  previous constant text := 'p.oid <> (''polygon_pair_activity.read_confirmed(uuid,uuid)''::regprocedure)::oid';
  updated constant text := 'p.oid NOT IN (''polygon_pair_activity.read_confirmed(uuid,uuid)''::regprocedure::oid, ''polygon_pair_activity.read_archive(uuid,uuid,text,integer)''::regprocedure::oid)';
BEGIN
 source := pg_get_viewdef('polygon_pair_activity.reader_acl'::regclass);
 IF length(source)-length(replace(source,previous,''))<>length(previous)
 THEN RAISE EXCEPTION 'Unexpected reader ACL definition'; END IF;
 EXECUTE 'CREATE OR REPLACE VIEW polygon_pair_activity.reader_acl AS '||replace(source,previous,updated);
 IF (SELECT valid FROM polygon_pair_activity.reader_acl) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'Unexpected effective privileges'; END IF;
END $allow_pair$;

\if :apply
-- Adding the reader changes the DDL generation. Revalidate both full
-- histories under the existing pinned rule before admitting any reads.
SELECT polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
DO $refresh$
DECLARE target uuid;
BEGIN
 FOR target IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
   IF polygon_prefix_replay.refresh(target) IS DISTINCT FROM true
   THEN RAISE EXCEPTION 'Archive certificate refresh failed'; END IF;
 END LOOP;
END $refresh$;
COMMIT;
\else
ROLLBACK;
\endif
