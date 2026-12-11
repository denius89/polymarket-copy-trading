\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL statement_timeout='15s';
SET LOCAL lock_timeout='2s';
SET LOCAL search_path=pg_catalog;
SET LOCAL log_statement='none';
SET LOCAL log_parameter_max_length=0;
SET LOCAL log_parameter_max_length_on_error=0;
SET LOCAL log_min_error_statement='panic';
SELECT set_config('shadow.activation_request',:'request_id'::uuid::text,true),
       set_config('shadow.expected_cluster',:'cluster_id',true),
       set_config('shadow.expected_database_oid',:'database_oid'::oid::text,true),
       set_config('shadow.expected_release',:'run_id'::uuid::text,true),
       set_config('shadow.expected_manifest',:'manifest_sha256',true),
       set_config('shadow.expected_wallet',:'release_wallet',true),
       set_config('shadow.anchor_material',:'anchor_material'::jsonb::text,true),
       set_config('shadow.writer_scram',:'writer_scram',true),
       set_config('shadow.issuer_scram',:'issuer_scram',true) \gset

DO $guard$
BEGIN
 IF session_user<>'postgres' OR inet_server_addr() IS NOT NULL OR current_database()<>'shadow_v00'
 OR (pg_control_system()).system_identifier::text IS DISTINCT FROM current_setting('shadow.expected_cluster')
 OR demo_delivery.activation_release() IS DISTINCT FROM current_setting('shadow.expected_release')::uuid
 OR NOT EXISTS (
   SELECT FROM polygon_live_activity.release_record r JOIN pg_database d ON d.datname=current_database()
   WHERE r.singleton AND r.database_name=d.datname AND r.database_oid=d.oid
     AND d.oid=current_setting('shadow.expected_database_oid')::oid
     AND r.run_id=current_setting('shadow.expected_release')::uuid
     AND r.manifest_sha256=current_setting('shadow.expected_manifest')
     AND r.manifest_sha256~'^[0-9a-f]{64}$'
     AND r.system_identifier=current_setting('shadow.expected_cluster')
 )
 THEN RAISE EXCEPTION 'Pinned closed activation release is unavailable' USING ERRCODE='55000'; END IF;
END
$guard$;

DO $enroll$
DECLARE target record; anchor jsonb:=current_setting('shadow.anchor_material')::jsonb;
  writer_scram text:=current_setting('shadow.writer_scram');
  issuer_scram text:=current_setting('shadow.issuer_scram');
  writer name; issuer name; suffix text; valid_through text;
BEGIN
 SELECT account.* INTO STRICT target
 FROM demo_delivery.pending_demo_assignments('polymarket') account
 JOIN demo_delivery.start_receipts r ON (r.outbox_id,r.session_id)=(account.request_id,account.session_id)
 JOIN polygon.paper_sessions s ON (s.id,s.user_id)=(account.session_id,account.owner_id)
 JOIN polygon_live_activity.release_record rel ON rel.singleton AND rel.run_id=account.run_id
 JOIN polygon.outbox_events event ON (event.id,event.session_id,event.receipt_id)=(r.outbox_id,r.session_id,s.start_receipt_id)
 JOIN polygon.command_receipts confirmation ON (confirmation.id,confirmation.result_session_id,confirmation.user_id)
                                                =(event.receipt_id,s.id,s.user_id)
 JOIN polygon.catalog_sources source ON source.id=s.source_id AND source.data_origin='public_api'
 JOIN polygon.traders trader ON (trader.id,trader.external_trader_id,trader.source_id,trader.venue_id)
                               =(s.trader_id,r.wallet,s.source_id,s.venue_id)
 JOIN polygon.settings_revisions settings ON (settings.id,settings.session_id)
                               =(s.current_settings_revision_id,s.id)
 WHERE account.request_id=current_setting('shadow.activation_request')::uuid
   AND r.venue='polymarket' AND event.kind='paper_session.started'
   AND event.consumer_name='paper_start_observer' AND event.schema_version='v1'
   AND confirmation.command_type='C06' AND confirmation.outcome='succeeded'
   AND settings.sizing_mode='fixed' AND account.wallet~'^0x[0-9a-f]{40}$'
   AND account.wallet=current_setting('shadow.expected_wallet')
   AND s.version=1 AND s.current_snapshot_version=1 AND polygon.session_valid(s.id)
   AND polygon_live.source_admitted(s.user_id,s.source_id,s.trader_id,s.trader_revision_id,s.venue_id)
 FOR UPDATE OF s;
 IF polygon.exact_keys(anchor,ARRAY['header','observedAt','digest']) IS DISTINCT FROM true
 OR polygon_live_activity.header(anchor->'header') IS DISTINCT FROM true
 OR polygon_live_activity.time_value(anchor->'observedAt') IS DISTINCT FROM true
 OR polygon_live_activity.sha_value(anchor->'digest') IS DISTINCT FROM true
 OR writer_scram=issuer_scram OR writer_scram !~ '^SCRAM-SHA-256\$4096:[A-Za-z0-9+/=]+\$[A-Za-z0-9+/=]+:[A-Za-z0-9+/=]+$'
 OR issuer_scram !~ '^SCRAM-SHA-256\$4096:[A-Za-z0-9+/=]+\$[A-Za-z0-9+/=]+:[A-Za-z0-9+/=]+$'
 THEN RAISE EXCEPTION 'Invalid scoped activation inputs'; END IF;
 IF (anchor->>'observedAt')::timestamptz NOT BETWEEN clock_timestamp()-interval '25 seconds' AND clock_timestamp()
 OR (anchor#>>'{header,timestampSeconds}')::numeric > extract(epoch FROM (anchor->>'observedAt')::timestamptz)
 THEN RAISE EXCEPTION 'The prepared activation block is stale or in the future'; END IF;

 suffix:=replace(target.session_id::text,'-','');
 writer:=('polygon_live_writer_'||suffix)::name;
 issuer:=('polygon_personal_issuer_'||suffix)::name;
 valid_through:=target.session_expires_at::text;
 IF to_regrole(writer::text) IS NOT NULL OR to_regrole(issuer::text) IS NOT NULL
 OR EXISTS(SELECT FROM polygon_live_activity.assignments WHERE session_id=target.session_id)
 THEN RAISE EXCEPTION 'Prior preparation requires reconciliation'; END IF;
 EXECUTE format('CREATE ROLE %I LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS PASSWORD %L VALID UNTIL %L',writer,writer_scram,valid_through);
 EXECUTE format('CREATE ROLE %I LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS PASSWORD %L VALID UNTIL %L',issuer,issuer_scram,valid_through);
 EXECUTE format('GRANT CONNECT ON DATABASE shadow_v00 TO %I,%I',writer,issuer);
 EXECUTE format('GRANT USAGE ON SCHEMA polygon TO %I,%I',writer,issuer);
 EXECUTE format('GRANT EXECUTE ON FUNCTION polygon.live_activity_arm(jsonb),polygon.live_activity_lookup(jsonb),
  polygon.live_activity_stop(jsonb),polygon.live_activity_ingest(jsonb),polygon.live_activity_resume(jsonb),
  polygon.personal_quote_scope_v1(uuid),polygon.personal_quote_lookup_v1(uuid,text),polygon.personal_quote_apply_v1(uuid,text) TO %I',writer);
 EXECUTE format('GRANT EXECUTE ON FUNCTION polygon.personal_quote_issue_v1(jsonb) TO %I',issuer);
 INSERT INTO polygon_live_activity.assignments
 SELECT s.id,gen_random_uuid(),1,current_database(),target.run_id,writer,writer::regrole::oid,
   s.user_id,s.source_id,s.venue_id,s.trader_id,s.trader_revision_id,target.wallet,
   'polygon-137-ctfv2-orderfilled-owner-v1',date_trunc('milliseconds',clock_timestamp())
 FROM polygon.paper_sessions s WHERE s.id=target.session_id;
 INSERT INTO polygon_buy.enrolled VALUES(target.session_id,target.owner_id,target.wallet,target.trader_revision_id,target.run_id);
 INSERT INTO polygon_live_activity.resume_patch
 SELECT true,target.session_id,target.run_id,writer,writer::regrole::oid,
   rel.manifest_sha256,'explicit-clean-stop-resume-v1',clock_timestamp(),'{}'
 FROM polygon_live_activity.release_record rel WHERE rel.singleton;
 IF polygon_live_activity.role_valid(writer::regrole::oid) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'Prepared writer exceeds role allowlist'; END IF;
 PERFORM set_config('shadow.activation_context',jsonb_build_object(
   'sid',target.session_id,'run',target.run_id,'wallet',target.wallet,'settings',target.settings_revision_id,
   'writer',writer,'issuer',issuer)::text,true);
END
$enroll$;

SELECT current_setting('shadow.activation_context')::jsonb->>'writer' AS scoped_writer \gset
SET LOCAL SESSION AUTHORIZATION :"scoped_writer";
DO $arm$
DECLARE ctx jsonb:=current_setting('shadow.activation_context')::jsonb;
  anchor jsonb:=current_setting('shadow.anchor_material')::jsonb;
  form jsonb; out jsonb;
BEGIN
 form:=jsonb_build_object('sessionId',ctx->'sid','runId',ctx->'run',
 'operationId',gen_random_uuid(),'evidenceSha256',anchor->'digest');
 out:=polygon.live_activity_arm(jsonb_build_object('session_id',ctx->'sid','request',
 form||jsonb_build_object('baseline',anchor->'header','baselineReceivedAt',anchor->'observedAt')));
 IF out->>'http' IS DISTINCT FROM '200' THEN RAISE EXCEPTION 'Preparing checkpoint failed: %',out->>'reason'; END IF;
 PERFORM set_config('shadow.activation_checkpoint',(out#>'{result,checkpoint}')::text,true);
 out:=polygon.live_activity_stop(jsonb_build_object('session_id',ctx->'sid','request',
 form||jsonb_build_object('operationId',gen_random_uuid(),'status','stopped')));
 IF out->>'http' IS DISTINCT FROM '200' OR out#>>'{result,status}' IS DISTINCT FROM 'stopped'
 THEN RAISE EXCEPTION 'Preparing stop receipt failed: %',out->>'reason'; END IF;
 PERFORM set_config('shadow.activation_stop',out::text,true);
END
$arm$;
SET LOCAL SESSION AUTHORIZATION postgres;

DO $bind$
DECLARE ctx jsonb:=current_setting('shadow.activation_context')::jsonb;
  anchor jsonb:=current_setting('shadow.anchor_material')::jsonb;
  sid uuid:=(ctx->>'sid')::uuid; issuer name:=(ctx->>'issuer')::name;
BEGIN
 PERFORM polygon_buy.bind_session(sid);
 INSERT INTO polygon_buy.issuer_scopes VALUES(sid,issuer::regrole::oid,issuer,ctx->>'wallet',(ctx->>'settings')::uuid);
 PERFORM polygon_buy.record_start_block(sid,convert_to(jsonb_build_object(
 'chainId',137,'method','eth_getBlockByNumber','tag','finalized','observedAt',anchor->'observedAt',
 'finalized',jsonb_build_object('number',anchor#>'{header,number}','hash',anchor#>'{header,hash}'),
 'canonicalHash',anchor#>'{header,hash}','evidenceRef',anchor->'digest')::text,'UTF8'));
END
$bind$;

SET LOCAL SESSION AUTHORIZATION :"scoped_writer";
DO $resume$
DECLARE ctx jsonb:=current_setting('shadow.activation_context')::jsonb;
  anchor jsonb:=current_setting('shadow.anchor_material')::jsonb;
  stopped jsonb:=current_setting('shadow.activation_stop')::jsonb; out jsonb;
BEGIN
 out:=polygon.live_activity_resume(jsonb_build_object('session_id',ctx->'sid','request',jsonb_build_object(
   'sessionId',ctx->'sid','runId',ctx->'run','operationId',gen_random_uuid(),'evidenceSha256',anchor->'digest',
   'expectedCheckpoint',current_setting('shadow.activation_checkpoint')::jsonb,'expectedHighWatermark','0'::text,
   'expectedLastOperationId',stopped#>'{result,operationId}')));
 IF out->>'http' IS DISTINCT FROM '200'
 OR out#>'{result,checkpoint}' IS DISTINCT FROM current_setting('shadow.activation_checkpoint')::jsonb
 THEN RAISE EXCEPTION 'Resume with prepared checkpoint failed: %',out->>'reason'; END IF;
END
$resume$;
SET LOCAL SESSION AUTHORIZATION postgres;
SET CONSTRAINTS ALL IMMEDIATE;
DO $final$
DECLARE ctx jsonb:=current_setting('shadow.activation_context')::jsonb;
BEGIN
 IF demo_delivery.app_financial_writer((ctx->>'sid')::uuid,'polymarket')
 IS DISTINCT FROM ((ctx->>'writer')::regrole::oid)
 THEN RAISE EXCEPTION 'Prepared seat lacks an authorized runtime'; END IF;
END
$final$;
COMMIT;
SELECT jsonb_build_object('sessionId',s.id,'requestId',r.outbox_id,'writerRole',a.writer_role,
                          'issuerRole',i.issuer_role,'runId',a.run_id,
                          'activationAnchor',polygon_buy.start_receipt(s.id))
FROM demo_delivery.start_receipts r JOIN polygon.paper_sessions s ON s.id=r.session_id
JOIN polygon_live_activity.assignments a ON a.session_id=s.id
JOIN polygon_buy.issuer_scopes i ON i.session_id=s.id
WHERE r.outbox_id=:'request_id'::uuid;
