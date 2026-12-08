-- One independent Polygon source epoch on a disposable two-session V5 clone.
-- psql vars: dedicated_system_id, epoch_publisher, stock_canonical_sha256, stock_window_sha256.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='30s';
SELECT set_config('polygon_prefix_replay.epoch_system',:'dedicated_system_id',true) AS bound_system,
       set_config('polygon_prefix_replay.epoch_publisher',:'epoch_publisher',true) AS bound_publisher,
       set_config('polygon_prefix_replay.epoch_canonical_sha',:'stock_canonical_sha256',true) AS bound_canonical,
       set_config('polygon_prefix_replay.epoch_window_sha',:'stock_window_sha256',true) AS bound_window \gset
DO $guard$
BEGIN
 IF session_user<>'postgres' OR current_user<>'postgres'
 OR polygon_prefix_replay.dedicated_scope_valid(current_setting('polygon_prefix_replay.epoch_system')) IS DISTINCT FROM true
 OR (SELECT array_agg(id ORDER BY id) FROM polygon.paper_sessions) IS DISTINCT FROM
    ARRAY['2d3c94e5-31f0-42fb-a93e-0b822f602cc1'::uuid,'a43fb6ea-3855-4dc2-a43e-dfabad9887f1'::uuid]
 OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_window)
 OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_pin)
 OR NOT EXISTS(SELECT FROM demo_delivery.fresh_polygon_cursors c
    JOIN demo_delivery.fresh_polygon_blocks retained USING(wallet,run_id)
    WHERE c.wallet='0x0d6a1ada6d7ff785ab4b7263d9ce8e2baa85aa98'
      AND c.run_id='357e7650-a8b9-423e-93f1-ea65d1ac0048' AND c.height>=98305617 AND retained.height=98305617
      AND (c.height>retained.height OR c.block_hash=retained.block_hash))
 OR to_regprocedure('demo_delivery.bind_pair_capacity_series(uuid,bigint,bigint,text)') IS NULL
 OR NOT EXISTS (SELECT FROM pg_trigger WHERE tgrelid='live_buy_core.intents'::regclass
      AND tgname='dedicated_one_signal_intent' AND tgenabled='A'
      AND tgfoid='polygon_prefix_replay.dedicated_assert_intent()'::regprocedure)
 THEN RAISE EXCEPTION 'An unused dedicated V5 pair at its original cursor is required' USING ERRCODE='42501'; END IF;
END $guard$;

CREATE TABLE polygon_prefix_replay.fresh_epoch_installation(
 singleton boolean PRIMARY KEY CHECK(singleton), cluster_id text NOT NULL,
 publisher name NOT NULL, publisher_oid oid NOT NULL
);
INSERT INTO polygon_prefix_replay.fresh_epoch_installation
SELECT true,current_setting('polygon_prefix_replay.epoch_system'),p.rolname,p.oid FROM pg_roles p
WHERE p.rolname=current_setting('polygon_prefix_replay.epoch_publisher')
  AND p.rolname::text ~ '^polygon_epoch_publisher_[0-9a-f]{32}$'
  AND NOT(p.rolsuper OR p.rolcreaterole OR p.rolcreatedb OR p.rolreplication OR p.rolbypassrls)
  AND NOT EXISTS(SELECT FROM pg_auth_members WHERE member=p.oid)
  AND NOT EXISTS(SELECT FROM pg_namespace n WHERE n.nspname IN
    ('polygon','polygon_buy','live_buy_core','polygon_live','polygon_live_activity','demo_delivery','polygon_prefix_replay')
    AND (has_schema_privilege(p.oid,n.oid,'USAGE') OR has_schema_privilege(p.oid,n.oid,'CREATE')));
DO $$ BEGIN
 IF NOT EXISTS(SELECT FROM polygon_prefix_replay.fresh_epoch_installation)
 THEN RAISE EXCEPTION 'A dedicated unprivileged epoch publisher is required' USING ERRCODE='42501'; END IF;
END $$;

CREATE TABLE polygon_prefix_replay.fresh_source_epochs(
 id uuid PRIMARY KEY, singleton boolean NOT NULL UNIQUE CHECK(singleton),
 source_run uuid NOT NULL UNIQUE, release_run uuid NOT NULL, wallet text NOT NULL,
 series_id uuid NOT NULL UNIQUE REFERENCES demo_delivery.pair_capacity_series(series_id),
 original_height bigint NOT NULL CHECK(original_height=98305617), original_hash text NOT NULL,
 anchor_height bigint NOT NULL CHECK(anchor_height>original_height), anchor_hash text NOT NULL,
 full_anchor jsonb NOT NULL, primary_witness jsonb NOT NULL, secondary_witness jsonb NOT NULL,
 start_ms bigint NOT NULL, registered_at timestamptz NOT NULL,
 CHECK(source_run<>release_run), FOREIGN KEY(wallet,source_run) REFERENCES demo_delivery.fresh_polygon_cursors(wallet,run_id),
 FOREIGN KEY(wallet,release_run) REFERENCES demo_delivery.fresh_polygon_cursors(wallet,run_id)
);
CREATE TABLE polygon_prefix_replay.fresh_epoch_signals(
 signal_id bigint PRIMARY KEY REFERENCES demo_delivery.signals(id),
 epoch_id uuid NOT NULL REFERENCES polygon_prefix_replay.fresh_source_epochs(id),
 wallet text NOT NULL, source_run uuid NOT NULL, height bigint NOT NULL,
 execution_key text NOT NULL, source_payload jsonb NOT NULL,
 UNIQUE(epoch_id,execution_key), FOREIGN KEY(wallet,source_run,height) REFERENCES demo_delivery.fresh_polygon_blocks(wallet,run_id,height)
);
CREATE FUNCTION polygon_prefix_replay.reject_epoch_mutation() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN RAISE EXCEPTION 'Independent Polygon source evidence is immutable' USING ERRCODE='23514'; END $$;
DO $$ DECLARE rel text;
BEGIN
 FOREACH rel IN ARRAY ARRAY['fresh_epoch_installation','fresh_source_epochs','fresh_epoch_signals'] LOOP
  EXECUTE format('REVOKE ALL ON polygon_prefix_replay.%I FROM PUBLIC,polygon_executor',rel);
  EXECUTE format('CREATE TRIGGER immutable_epoch BEFORE UPDATE OR DELETE OR TRUNCATE ON polygon_prefix_replay.%I '
    ||'FOR EACH STATEMENT EXECUTE FUNCTION polygon_prefix_replay.reject_epoch_mutation()',rel);
 END LOOP;
END $$;

CREATE FUNCTION polygon_prefix_replay.fresh_epoch_witness_valid(w jsonb,h jsonb,at_time timestamptz) RETURNS boolean
LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE seen timestamptz;
BEGIN
 IF polygon.exact_keys(w,ARRAY['providerId','chainId','finalizedHeight','header','observedAt','evidenceSha256']) IS DISTINCT FROM true
    OR (w->>'providerId' ~ '^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}$') IS DISTINCT FROM true
    OR w->'chainId' IS DISTINCT FROM '137'::jsonb OR w->'header' IS DISTINCT FROM h
    OR polygon_live_activity.sha_value(w->'evidenceSha256') IS DISTINCT FROM true
    OR polygon_live_activity.time_value(w->'observedAt') IS DISTINCT FROM true
    OR polygon_live_activity.uint(w->'finalizedHeight') IS DISTINCT FROM true
 THEN RETURN false; END IF;
 seen:=(w->>'observedAt')::timestamptz;
 RETURN seen BETWEEN at_time-interval '15 seconds' AND at_time
    AND (w->>'finalizedHeight')::numeric >= (h->>'number')::numeric
    AND (h->>'timestampSeconds')::numeric BETWEEN extract(epoch FROM seen-interval '15 seconds') AND extract(epoch FROM seen);
END $$;

CREATE FUNCTION polygon_prefix_replay.register_fresh_source_epoch(
 expected_system_id text, epoch uuid, source_run uuid, series uuid, anchor_header jsonb,
 primary_witness jsonb, secondary_witness jsonb, publisher name
) RETURNS jsonb
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE cfg polygon_prefix_replay.fresh_epoch_installation; existing polygon_prefix_replay.fresh_source_epochs;
        original demo_delivery.fresh_polygon_cursors; retained_hash text; opened_at timestamptz; at_ms bigint; admitted jsonb;
        wallet_value constant text:='0x0d6a1ada6d7ff785ab4b7263d9ce8e2baa85aa98';
        release_value constant uuid:='357e7650-a8b9-423e-93f1-ea65d1ac0048';
        anchor_number bigint;
BEGIN
 SELECT * INTO STRICT cfg FROM polygon_prefix_replay.fresh_epoch_installation WHERE singleton;
 IF session_user<>'postgres' OR current_user<>'postgres' OR cfg.cluster_id IS DISTINCT FROM expected_system_id
    OR polygon_prefix_replay.dedicated_scope_valid(cfg.cluster_id) IS DISTINCT FROM true
    OR current_setting('transaction_isolation')<>'serializable' OR cfg.publisher IS DISTINCT FROM publisher
    OR epoch IS NULL OR source_run IS NULL OR series IS NULL OR source_run=release_value
 THEN RAISE EXCEPTION 'Dedicated epoch operator required' USING ERRCODE='42501'; END IF;
 PERFORM pg_advisory_xact_lock(17851130,1);
 SELECT * INTO existing FROM polygon_prefix_replay.fresh_source_epochs WHERE singleton;
 IF FOUND THEN
   IF ROW(existing.id,existing.source_run,existing.series_id,existing.full_anchor,existing.primary_witness,existing.secondary_witness)
      IS DISTINCT FROM ROW(epoch,source_run,series,anchor_header,primary_witness,secondary_witness)
   THEN RAISE EXCEPTION 'A different source epoch is already registered' USING ERRCODE='23505'; END IF;
   RETURN jsonb_build_object('epochId',epoch,'sourceRunId',source_run,'seriesId',series,
       'height',existing.anchor_height::text,'hash',existing.anchor_hash,'startMs',existing.start_ms);
 END IF;
 IF EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_window)
 OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_pin)
 OR polygon_live_activity.header(anchor_header) IS DISTINCT FROM true
 OR NOT pg_input_is_valid(anchor_header->>'number','bigint')
 OR NOT pg_input_is_valid(anchor_header->>'timestampSeconds','bigint')
 OR EXISTS(SELECT FROM demo_delivery.fresh_polygon_cursors WHERE run_id=source_run)
 OR EXISTS(SELECT FROM demo_delivery.pair_capacity_series WHERE series_id=series)
 THEN RAISE EXCEPTION 'Expected an unused epoch, source namespace and dedicated window' USING ERRCODE='55000'; END IF;
 PERFORM 1 FROM demo_delivery.traders WHERE venue='polymarket' AND trader_key=wallet_value FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Original trader unavailable' USING ERRCODE='55000'; END IF;
 SELECT * INTO STRICT original FROM demo_delivery.fresh_polygon_cursors
 WHERE (wallet,run_id)=(wallet_value,release_value) FOR SHARE;
 SELECT block_hash INTO STRICT retained_hash FROM demo_delivery.fresh_polygon_blocks
 WHERE (wallet,run_id,height)=(wallet_value,release_value,98305617::bigint);
 opened_at:=clock_timestamp();
 at_ms:=floor(extract(epoch FROM opened_at)*1000)::bigint;
 anchor_number:=(anchor_header->>'number')::bigint;
 IF original.height<98305617 OR anchor_number<=original.height
    OR (original.height=98305617 AND original.block_hash IS DISTINCT FROM retained_hash)
    OR polygon_prefix_replay.fresh_epoch_witness_valid(primary_witness,anchor_header,opened_at) IS DISTINCT FROM true
    OR polygon_prefix_replay.fresh_epoch_witness_valid(secondary_witness,anchor_header,opened_at) IS DISTINCT FROM true
    OR lower(primary_witness->>'providerId') IS NOT DISTINCT FROM lower(secondary_witness->>'providerId')
    OR primary_witness->>'evidenceSha256' IS NOT DISTINCT FROM secondary_witness->>'evidenceSha256'
 THEN RAISE EXCEPTION 'Independent fresh finalized witnesses required' USING ERRCODE='55000'; END IF;
 IF EXISTS(SELECT FROM demo_delivery.jobs j WHERE j.finished_at IS NULL AND j.lease_until>opened_at)
 OR (SELECT array_agg(session_id ORDER BY session_id) FROM demo_delivery.subscriptions
     WHERE (venue,trader_key)=('polymarket',wallet_value)) IS DISTINCT FROM
     ARRAY['2d3c94e5-31f0-42fb-a93e-0b822f602cc1'::uuid,'a43fb6ea-3855-4dc2-a43e-dfabad9887f1'::uuid]
 OR EXISTS(SELECT FROM live_buy_core.intents i WHERE NOT EXISTS (
      SELECT FROM live_buy_core.executions e WHERE (e.session_id,e.intent_id)=(i.session_id,i.id)))
 THEN RAISE EXCEPTION 'Existing pair must be reconciled before registration' USING ERRCODE='55000'; END IF;
 -- The existing stock binding counts the previous 20 results against the old
 -- release. The isolated cursor and all epoch BUYs become visible afterwards.
 admitted:=demo_delivery.bind_pair_capacity_series(series,anchor_number,at_ms,anchor_header->>'hash');
 IF (admitted->>'seriesId',admitted->>'afterHeight',admitted->>'afterHash',admitted->>'startMs') IS DISTINCT FROM
    (series::text,anchor_number::text,anchor_header->>'hash',at_ms::text)
 THEN RAISE EXCEPTION 'Stock series boundary disagrees' USING ERRCODE='55000'; END IF;
 INSERT INTO demo_delivery.fresh_polygon_cursors VALUES
   (wallet_value,source_run,anchor_number,anchor_header->>'hash',anchor_number,anchor_header->>'hash');
 INSERT INTO polygon_prefix_replay.fresh_source_epochs VALUES(epoch,true,source_run,release_value,wallet_value,series,
   98305617,retained_hash,anchor_number,anchor_header->>'hash',anchor_header,primary_witness,secondary_witness,at_ms,opened_at);
 -- The separately witnessed anchor is retained above as a starting checkpoint.
 -- No canonical block row or event list is manufactured for the anchor itself.
 RETURN jsonb_build_object('epochId',epoch,'sourceRunId',source_run,'seriesId',series,
       'height',anchor_number::text,'hash',anchor_header->>'hash','startMs',at_ms);
END $$;

CREATE TABLE polygon_prefix_replay.fresh_epoch_headers(
 epoch_id uuid NOT NULL REFERENCES polygon_prefix_replay.fresh_source_epochs(id),
 wallet text NOT NULL, source_run uuid NOT NULL, height bigint NOT NULL,
 header jsonb NOT NULL CHECK(polygon_live_activity.header(header) IS TRUE),
 PRIMARY KEY(epoch_id,height), FOREIGN KEY(wallet,source_run,height) REFERENCES demo_delivery.fresh_polygon_blocks(wallet,run_id,height),
 CHECK(height=(header->>'number')::bigint)
);
REVOKE ALL ON polygon_prefix_replay.fresh_epoch_headers FROM PUBLIC,polygon_executor;
CREATE TRIGGER immutable_epoch BEFORE UPDATE OR DELETE OR TRUNCATE ON polygon_prefix_replay.fresh_epoch_headers
FOR EACH STATEMENT EXECUTE FUNCTION polygon_prefix_replay.reject_epoch_mutation();

CREATE FUNCTION polygon_prefix_replay.fresh_epoch_checkpoint(epoch uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
 SELECT jsonb_build_object('epochId',e.id,'sourceRunId',e.source_run,'runId',e.release_run,
        'wallet',e.wallet,'height',c.height::text,'hash',c.block_hash)
 FROM polygon_prefix_replay.fresh_source_epochs e
 JOIN demo_delivery.fresh_polygon_cursors c ON (c.wallet,c.run_id,c.start_block,c.start_hash)=
      (e.wallet,e.source_run,e.anchor_height,e.anchor_hash)
 JOIN demo_delivery.fresh_polygon_cursors original ON (original.wallet,original.run_id)=(e.wallet,e.release_run)
 JOIN demo_delivery.fresh_polygon_blocks retained ON (retained.wallet,retained.run_id,retained.height,retained.block_hash)=
      (e.wallet,e.release_run,e.original_height,e.original_hash)
 CROSS JOIN polygon_prefix_replay.fresh_epoch_installation cfg
 JOIN pg_roles r ON (r.oid,r.rolname)=(cfg.publisher_oid,cfg.publisher)
 WHERE e.id=$1 AND cfg.singleton AND original.height BETWEEN e.original_height AND e.anchor_height
   AND (original.height<>e.original_height OR original.block_hash=e.original_hash)
   AND (original.height<>e.anchor_height OR original.block_hash=e.anchor_hash)
   AND r.rolname=session_user AND r.rolcanlogin AND r.rolvaliduntil>statement_timestamp()
   AND NOT(r.rolsuper OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls)
   AND NOT EXISTS(SELECT FROM pg_auth_members WHERE member=r.oid)
   AND polygon_prefix_replay.dedicated_scope_valid(cfg.cluster_id)
$$;

CREATE FUNCTION polygon_prefix_replay.publish_fresh_epoch_range(epoch uuid, blocks jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE e polygon_prefix_replay.fresh_source_epochs; scope jsonb; w polygon_prefix_replay.dedicated_signal_window;
        c demo_delivery.fresh_polygon_cursors; prior demo_delivery.fresh_polygon_blocks;
        block jsonb; h jsonb; prev jsonb; event jsonb; stable_events jsonb; n bigint; previous_index bigint;
        pos bigint; occurred timestamptz; received timestamptz; expires timestamptz; result record;
        signals jsonb:='[]'; new_jobs bigint:=0;
BEGIN
 IF current_setting('transaction_isolation')<>'read committed' OR jsonb_typeof(blocks) IS DISTINCT FROM 'array'
    OR jsonb_array_length(blocks) NOT BETWEEN 1 AND 16 OR octet_length(blocks::text)>4194304
 THEN RAISE EXCEPTION 'Invalid fresh Polygon epoch range' USING ERRCODE='22023'; END IF;
 scope:=polygon_prefix_replay.fresh_epoch_checkpoint(epoch);
 IF scope IS NULL THEN RAISE EXCEPTION 'Independent Polygon publisher unavailable' USING ERRCODE='42501'; END IF;
 SELECT * INTO STRICT e FROM polygon_prefix_replay.fresh_source_epochs WHERE id=epoch;
 -- Pinning takes FOR UPDATE on this same row. Its acknowledgement seals future publication.
 SELECT * INTO w FROM polygon_prefix_replay.dedicated_signal_window WHERE singleton FOR SHARE;
 IF w.singleton IS DISTINCT FROM true OR clock_timestamp()>=w.until_at OR w.armed_at<e.registered_at
    OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_pin)
 THEN RAISE EXCEPTION 'The dedicated window is closed or already pinned' USING ERRCODE='55000'; END IF;
 PERFORM 1 FROM demo_delivery.traders WHERE venue='polymarket' AND trader_key=e.wallet FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Original trader unavailable' USING ERRCODE='55000'; END IF;
 PERFORM 1 FROM demo_delivery.fresh_polygon_cursors
 WHERE (wallet,run_id)=(e.wallet,e.release_run) AND height BETWEEN e.original_height AND e.anchor_height
   AND (height<>e.original_height OR block_hash=e.original_hash)
   AND (height<>e.anchor_height OR block_hash=e.anchor_hash) FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Original source cursor changed' USING ERRCODE='40001'; END IF;
 SELECT * INTO STRICT c FROM demo_delivery.fresh_polygon_cursors
 WHERE (wallet,run_id)=(e.wallet,e.source_run) FOR UPDATE;
 IF (SELECT array_agg(session_id ORDER BY session_id) FROM demo_delivery.subscriptions
     WHERE (venue,trader_key)=('polymarket',e.wallet)) IS DISTINCT FROM
     ARRAY['2d3c94e5-31f0-42fb-a93e-0b822f602cc1'::uuid,'a43fb6ea-3855-4dc2-a43e-dfabad9887f1'::uuid]
 THEN RAISE EXCEPTION 'Epoch subscriptions no longer match the isolated pair' USING ERRCODE='55000'; END IF;
 prev:=e.full_anchor;
 IF c.height>e.anchor_height THEN
   SELECT header INTO STRICT prev FROM polygon_prefix_replay.fresh_epoch_headers
   WHERE epoch_id=epoch AND height=c.height AND header->>'hash'=c.block_hash;
 END IF;
 FOR block IN SELECT value FROM jsonb_array_elements(blocks) LOOP
   h:=block->'header';
   IF polygon.exact_keys(block,ARRAY['header','events']) IS DISTINCT FROM true
      OR polygon_live_activity.header(h) IS DISTINCT FROM true
      OR NOT pg_input_is_valid(h->>'number','bigint')
      OR NOT pg_input_is_valid(h->>'timestampSeconds','bigint')
      OR jsonb_typeof(block->'events') IS DISTINCT FROM 'array' OR jsonb_array_length(block->'events')>128
   THEN RAISE EXCEPTION 'Invalid confirmed Polygon epoch block' USING ERRCODE='22023'; END IF;
   n:=(h->>'number')::bigint;
   IF n<=e.anchor_height OR (h->>'timestampSeconds')::numeric > extract(epoch FROM clock_timestamp()) THEN
     RAISE EXCEPTION 'Epoch block is outside its adopted boundary' USING ERRCODE='22023'; END IF;
   occurred:=to_timestamp((h->>'timestampSeconds')::bigint);
   previous_index:=-1;
   FOR event IN SELECT value FROM jsonb_array_elements(block->'events') LOOP
     IF event#>>'{payload,kind}' IS DISTINCT FROM 'polygon-finalized-buy'
        OR event#>'{payload,header}' IS DISTINCT FROM h
        OR polygon_live_activity.log_shape(event#>'{payload,log}') IS DISTINCT FROM true
        OR event#>>'{payload,log,owner}' IS DISTINCT FROM e.wallet
        OR event#>>'{payload,log,blockHash}' IS DISTINCT FROM h->>'hash'
        OR event#>>'{payload,log,blockNumber}' IS DISTINCT FROM h->>'number'
        OR event#>>'{payload,log,side}' IS DISTINCT FROM 'BUY'
        OR (event->>'logIndex' ~ '^(0|[1-9][0-9]{0,14})$') IS DISTINCT FROM true
        OR event#>>'{payload,log,logIndex}' IS DISTINCT FROM event->>'logIndex'
        OR event->>'executionKey' IS DISTINCT FROM '137:'||(event#>>'{payload,log,transactionHash}')||':'||(event->>'logIndex')
        OR (event->>'occurredAt')::timestamptz IS DISTINCT FROM occurred
        OR (event->>'expiresAt')::timestamptz IS DISTINCT FROM occurred+interval '30 seconds'
        OR event->>'firstReceivedAt' IS NULL
     THEN RAISE EXCEPTION 'Polygon event is outside the verified block' USING ERRCODE='23514'; END IF;
     pos:=(event->>'logIndex')::bigint;
     received:=(event->>'firstReceivedAt')::timestamptz;
     IF pos<=previous_index OR received<occurred OR received>clock_timestamp() THEN
       RAISE EXCEPTION 'Polygon epoch order or arrival time differs' USING ERRCODE='23514'; END IF;
     previous_index:=pos;
   END LOOP;
   SELECT COALESCE(jsonb_agg(value-'firstReceivedAt' ORDER BY ordinality),'[]'::jsonb) INTO stable_events
   FROM jsonb_array_elements(block->'events') WITH ORDINALITY;
   IF n<=c.height THEN
     SELECT * INTO prior FROM demo_delivery.fresh_polygon_blocks WHERE (wallet,run_id,height)=(e.wallet,e.source_run,n);
     IF NOT FOUND OR prior.events IS DISTINCT FROM stable_events OR NOT EXISTS (
        SELECT FROM polygon_prefix_replay.fresh_epoch_headers x WHERE (x.epoch_id,x.height,x.header)=(epoch,n,h))
     THEN RAISE EXCEPTION 'Conflicting Polygon epoch block replay' USING ERRCODE='23514'; END IF;
   ELSE
     IF n<>c.height+1 OR h->>'parentHash' IS DISTINCT FROM c.block_hash
        OR (h->>'timestampSeconds')::numeric < (prev->>'timestampSeconds')::numeric
        OR EXISTS(SELECT FROM demo_delivery.fresh_polygon_blocks f WHERE (f.wallet,f.run_id,f.height)=(e.wallet,e.release_run,n))
     THEN RAISE EXCEPTION 'Polygon epoch block does not extend its own checkpoint' USING ERRCODE='23514'; END IF;
     INSERT INTO demo_delivery.fresh_polygon_blocks VALUES(e.wallet,e.source_run,n,h->>'hash',h->>'parentHash',stable_events);
     INSERT INTO polygon_prefix_replay.fresh_epoch_headers VALUES(epoch,e.wallet,e.source_run,n,h);
     FOR event IN SELECT value FROM jsonb_array_elements(block->'events') LOOP
       received:=(event->>'firstReceivedAt')::timestamptz;
       expires:=(event->>'expiresAt')::timestamptz;
       SELECT * INTO STRICT result FROM demo_delivery.publish('polymarket',e.wallet,event->>'executionKey',occurred,
           received,expires,event->'payload');
       -- The stock publisher deduplicates by execution key and requires exact payload and times.
       -- A duplicate with fewer jobs must not silently enroll a previously excluded account.
       IF (SELECT count(*) FROM demo_delivery.jobs WHERE signal_id=result.signal_id)<>2
       OR NOT EXISTS(SELECT FROM demo_delivery.signals s WHERE s.id=result.signal_id
           AND (s.venue,s.trader_key,s.execution_key,s.occurred_at,s.expires_at,s.payload)=
               ('polymarket',e.wallet,event->>'executionKey',occurred,expires,event->'payload'))
       THEN RAISE EXCEPTION 'Polygon epoch job or source identity differs' USING ERRCODE='23514'; END IF;
       INSERT INTO polygon_prefix_replay.fresh_epoch_signals
          VALUES(result.signal_id,epoch,e.wallet,e.source_run,n,event->>'executionKey',event->'payload');
       new_jobs:=new_jobs+result.enqueued;
     END LOOP;
     c.height:=n; c.block_hash:=h->>'hash'; prev:=h;
   END IF;
   signals:=signals||coalesce((SELECT jsonb_agg(jsonb_build_object('signalId',s.id::text,'block',n::text,
          'executionKey',s.execution_key,'expiresAt',s.expires_at) ORDER BY s.id)
      FROM polygon_prefix_replay.fresh_epoch_signals f JOIN demo_delivery.signals s ON s.id=f.signal_id
      WHERE (f.epoch_id,f.height)=(epoch,n)), '[]'::jsonb);
 END LOOP;
 IF clock_timestamp()>=w.until_at OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_pin) THEN
    RAISE EXCEPTION 'Dedicated window closed during the publication' USING ERRCODE='40001'; END IF;
 UPDATE demo_delivery.fresh_polygon_cursors SET height=c.height,block_hash=c.block_hash
 WHERE (wallet,run_id)=(e.wallet,e.source_run);
 RETURN jsonb_build_object('height',c.height::text,'hash',c.block_hash,'enqueued',new_jobs,'signals',signals);
END $$;

CREATE FUNCTION polygon_prefix_replay.fresh_epoch_canonical_run(sid uuid, sig bigint) RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
 SELECT e.source_run FROM polygon_prefix_replay.fresh_epoch_signals x
 JOIN polygon_prefix_replay.fresh_source_epochs e ON (e.id,e.wallet,e.source_run)=(x.epoch_id,x.wallet,x.source_run)
 JOIN polygon_prefix_replay.fresh_epoch_headers h ON (h.epoch_id,h.wallet,h.source_run,h.height)=(e.id,e.wallet,e.source_run,x.height)
 JOIN demo_delivery.signals s ON (s.id,s.execution_key,s.payload)=(x.signal_id,x.execution_key,x.source_payload)
 JOIN demo_delivery.fresh_polygon_cursors tip ON (tip.wallet,tip.run_id,tip.start_block,tip.start_hash)=
      (e.wallet,e.source_run,e.anchor_height,e.anchor_hash)
 JOIN polygon_live_activity.assignments a ON (a.session_id,a.run_id,a.owner_address)=(sid,e.release_run,e.wallet)
 CROSS JOIN polygon_prefix_replay.fresh_epoch_installation cfg
 WHERE x.signal_id=sig AND cfg.singleton AND polygon_prefix_replay.dedicated_scope_valid(cfg.cluster_id)
   AND sid IN ('2d3c94e5-31f0-42fb-a93e-0b822f602cc1'::uuid,'a43fb6ea-3855-4dc2-a43e-dfabad9887f1'::uuid)
   AND tip.height>=x.height AND x.height>e.anchor_height AND s.payload->'header'=h.header
$$;

CREATE FUNCTION polygon_prefix_replay.fresh_epoch_has_signal(sig bigint) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
 SELECT EXISTS(SELECT FROM polygon_prefix_replay.fresh_epoch_signals x WHERE x.signal_id=$1)
$$;

CREATE FUNCTION polygon_prefix_replay.fresh_epoch_window_admits(sid uuid,sig bigint) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
 SELECT EXISTS (
 SELECT FROM demo_delivery.pair_live_series_for_signal(sig) c
 JOIN polygon_prefix_replay.fresh_source_epochs e ON
    (e.wallet,e.release_run,e.anchor_height,e.anchor_hash,e.start_ms)=(c.wallet,c.release_id,c.after_height,c.after_hash,c.start_ms)
 JOIN demo_delivery.pair_capacity_series assigned ON assigned.series_id=e.series_id
   AND (assigned.wallet,assigned.release_id,assigned.after_height,assigned.after_hash,assigned.start_ms)=
       (c.wallet,c.release_id,c.after_height,c.after_hash,c.start_ms)
 JOIN demo_delivery.signals s ON s.id=sig AND s.trader_key=c.wallet AND s.venue='polymarket'
 JOIN demo_delivery.fresh_polygon_cursors original ON (original.wallet,original.run_id)=(e.wallet,e.release_run)
 JOIN demo_delivery.fresh_polygon_blocks retained ON (retained.wallet,retained.run_id,retained.height,retained.block_hash)=
     (e.wallet,e.release_run,e.original_height,e.original_hash)
 CROSS JOIN LATERAL (
    SELECT ev.item->>'executionKey' AS execution_key,ev.item->'payload' AS payload
    FROM demo_delivery.fresh_polygon_blocks f CROSS JOIN LATERAL jsonb_array_elements(f.events) ev(item)
    WHERE (f.wallet,f.run_id)=(e.wallet,e.source_run) AND f.height>e.anchor_height
      AND f.height<=(s.payload#>>'{header,number}')::bigint
      AND ev.item#>>'{payload,kind}'='polygon-finalized-buy'
      AND ev.item#>>'{payload,log,owner}'=e.wallet AND ev.item#>>'{payload,log,side}'='BUY'
      AND (ev.item#>>'{payload,header,timestampSeconds}')::bigint*1000>=c.start_ms
    ORDER BY f.height,(ev.item#>>'{payload,log,logIndex}')::numeric LIMIT 10
 ) first_ten
 WHERE c.singleton AND original.height BETWEEN e.original_height AND e.anchor_height
   AND (original.height<>e.original_height OR original.block_hash=e.original_hash)
   AND (original.height<>e.anchor_height OR original.block_hash=e.anchor_hash)
   AND (first_ten.execution_key,first_ten.payload)=(s.execution_key,s.payload)
   AND polygon_prefix_replay.fresh_epoch_canonical_run(sid,sig)=e.source_run
 );
$$;

-- Keep the installed canonical reader's checks. Only its selection of the
-- source namespace gains provenance; the new epoch never shares old heights.
-- Keep the existing guarded window and provide its unchanged legacy branch.
DO $compose$
DECLARE canonical regprocedure:='demo_delivery.pair_live_canonical(uuid,bigint)'::regprocedure;
        active_window regprocedure:='polygon_prefix_replay.dedicated_stock_pair_live_window_admits(uuid,bigint)'::regprocedure;
        body text; owner_name name; preserve_as text; installed_window text;
        join_anchor constant text:='(a.owner_address,a.run_id,(s.payload#>>''{header,number}'')::bigint)';
BEGIN
 SELECT pg_get_functiondef(p.oid),pg_get_userbyid(p.proowner) INTO STRICT body,owner_name
 FROM pg_proc p WHERE p.oid=canonical AND p.prosecdef AND p.provolatile='s' AND p.proargnames=ARRAY['sid','sig']
     AND p.proconfig=ARRAY['search_path=pg_catalog'];
 IF encode(sha256(convert_to(body,'UTF8')),'hex') IS DISTINCT FROM current_setting('polygon_prefix_replay.epoch_canonical_sha')
    OR cardinality(string_to_array(body,join_anchor))<>2
 THEN RAISE EXCEPTION 'Unexpected stock canonical Polygon reader' USING ERRCODE='55000'; END IF;
 EXECUTE replace(body,join_anchor,'(a.owner_address,CASE WHEN polygon_prefix_replay.fresh_epoch_has_signal(sig) '
   ||'THEN polygon_prefix_replay.fresh_epoch_canonical_run(sid,sig) ELSE a.run_id END,(s.payload#>>''{header,number}'')::bigint)');
 EXECUTE format('GRANT USAGE ON SCHEMA polygon_prefix_replay TO %I',owner_name);
 EXECUTE format('GRANT EXECUTE ON FUNCTION polygon_prefix_replay.fresh_epoch_canonical_run(uuid,bigint),'
   ||'polygon_prefix_replay.fresh_epoch_has_signal(bigint) TO %I',owner_name);
 SELECT pg_get_functiondef(p.oid),pg_get_userbyid(p.proowner) INTO STRICT body,owner_name
 FROM pg_proc p WHERE p.oid=active_window AND p.prosecdef AND p.provolatile='s' AND p.proargnames=ARRAY['sid','sig']
     AND p.proconfig=ARRAY['search_path=pg_catalog'];
 IF encode(sha256(convert_to(body,'UTF8')),'hex') IS DISTINCT FROM current_setting('polygon_prefix_replay.epoch_window_sha')
    OR split_part(body,E'\n',1)<>'CREATE OR REPLACE FUNCTION polygon_prefix_replay.dedicated_stock_pair_live_window_admits(sid uuid, sig bigint)'
 THEN RAISE EXCEPTION 'Unexpected stock Polygon window' USING ERRCODE='55000'; END IF;
 preserve_as:='CREATE FUNCTION polygon_prefix_replay.fresh_epoch_legacy_window(sid uuid, sig bigint)'
   ||substr(body,strpos(body,E'\n'));
 EXECUTE preserve_as;
 EXECUTE 'REVOKE ALL ON FUNCTION polygon_prefix_replay.fresh_epoch_legacy_window(uuid,bigint) FROM PUBLIC';
 EXECUTE format('ALTER FUNCTION polygon_prefix_replay.fresh_epoch_legacy_window(uuid,bigint) OWNER TO %I',owner_name);
 EXECUTE format('GRANT USAGE ON SCHEMA polygon_prefix_replay TO %I',owner_name);
 EXECUTE format('GRANT EXECUTE ON FUNCTION polygon_prefix_replay.fresh_epoch_has_signal(bigint),'
   ||'polygon_prefix_replay.fresh_epoch_window_admits(uuid,bigint) TO %I',owner_name);
 SELECT pg_get_functiondef('demo_delivery.pair_live_window_admits(uuid,bigint)'::regprocedure) INTO STRICT installed_window;
 IF position('polygon_prefix_replay.dedicated_signal_allowed(sid,sig) IS TRUE' IN installed_window)=0
    OR position('polygon_prefix_replay.dedicated_stock_pair_live_window_admits(sid,sig) IS TRUE' IN installed_window)=0
 THEN RAISE EXCEPTION 'Dedicated one-signal gate missing' USING ERRCODE='55000'; END IF;
END $compose$;

CREATE OR REPLACE FUNCTION polygon_prefix_replay.dedicated_stock_pair_live_window_admits(sid uuid,sig bigint) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
 SELECT CASE WHEN polygon_prefix_replay.fresh_epoch_has_signal(sig)
      THEN polygon_prefix_replay.fresh_epoch_window_admits(sid,sig)
      ELSE polygon_prefix_replay.fresh_epoch_legacy_window(sid,sig) END
$$;

REVOKE ALL ON FUNCTION polygon_prefix_replay.reject_epoch_mutation(),
 polygon_prefix_replay.fresh_epoch_witness_valid(jsonb,jsonb,timestamptz),
 polygon_prefix_replay.register_fresh_source_epoch(text,uuid,uuid,uuid,jsonb,jsonb,jsonb,name),
 polygon_prefix_replay.fresh_epoch_checkpoint(uuid),polygon_prefix_replay.publish_fresh_epoch_range(uuid,jsonb),
 polygon_prefix_replay.fresh_epoch_canonical_run(uuid,bigint),polygon_prefix_replay.fresh_epoch_has_signal(bigint),
 polygon_prefix_replay.fresh_epoch_window_admits(uuid,bigint) FROM PUBLIC,polygon_executor;
DO $grant$ DECLARE writer name;
BEGIN
 SELECT publisher INTO STRICT writer FROM polygon_prefix_replay.fresh_epoch_installation WHERE singleton;
 EXECUTE format('GRANT USAGE ON SCHEMA polygon_prefix_replay TO %I',writer);
 EXECUTE format('GRANT EXECUTE ON FUNCTION polygon_prefix_replay.fresh_epoch_checkpoint(uuid),'
   ||'polygon_prefix_replay.publish_fresh_epoch_range(uuid,jsonb) TO %I',writer);
END $grant$;
COMMIT;
