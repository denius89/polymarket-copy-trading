-- Dedicated V5 candidate. Install only after the armed financial window ends.
-- psql var: dedicated_system_id. No data backfill or archive pagination changes.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='30s';
SELECT set_config('polygon_prefix_replay.recent_buys_system',:'dedicated_system_id',true) AS bound_system \gset
DO $guard$
BEGIN
 IF session_user<>'postgres' OR current_user<>'postgres'
 OR polygon_prefix_replay.dedicated_scope_valid(current_setting('polygon_prefix_replay.recent_buys_system')) IS DISTINCT FROM true
 OR (SELECT array_agg(id ORDER BY id) FROM polygon.paper_sessions) IS DISTINCT FROM
    ARRAY['2d3c94e5-31f0-42fb-a93e-0b822f602cc1'::uuid,'a43fb6ea-3855-4dc2-a43e-dfabad9887f1'::uuid]
 OR (SELECT count(DISTINCT user_id) FROM polygon.paper_sessions)<>2
 OR NOT EXISTS (SELECT FROM polygon_prefix_replay.fresh_epoch_installation cfg
       JOIN polygon_prefix_replay.dedicated_signal_window w ON (w.singleton,w.cluster_id)=(cfg.singleton,cfg.cluster_id)
       JOIN polygon_prefix_replay.fresh_source_epochs e ON e.singleton=w.singleton
       WHERE cfg.cluster_id=current_setting('polygon_prefix_replay.recent_buys_system')
         AND clock_timestamp()>=w.until_at
         AND (EXISTS (SELECT FROM polygon_prefix_replay.dedicated_signal_pin pin
                      JOIN polygon_prefix_replay.fresh_epoch_signals es ON es.signal_id=pin.signal_id
                      WHERE pin.singleton=w.singleton
                        AND (es.epoch_id,es.wallet,es.source_run)=(e.id,e.wallet,e.source_run))
              OR (NOT EXISTS (SELECT FROM polygon_prefix_replay.dedicated_signal_pin)
                  AND NOT EXISTS (SELECT FROM polygon_prefix_replay.fresh_epoch_signals es WHERE es.epoch_id=e.id))))
 OR EXISTS (SELECT FROM pg_roles role WHERE role.rolcanlogin AND role.oid IN (
        SELECT publisher_oid FROM polygon_prefix_replay.fresh_epoch_installation
        UNION ALL SELECT writer_oid FROM polygon_live_activity.assignments
        UNION ALL SELECT issuer_oid FROM polygon_buy.issuer_scopes))
 OR EXISTS (SELECT FROM demo_delivery.jobs j WHERE j.finished_at IS NULL AND j.lease_until>clock_timestamp())
 THEN RAISE EXCEPTION 'A closed dedicated Polygon epoch with reconciled signal state is required' USING ERRCODE='42501'; END IF;
END $guard$;

-- Keep stock auth and account validation. polygon.guard() takes shared row
-- locks, so the wrapper follows the existing SERIALIZABLE read transaction
-- protocol. This RPC itself has no writes and needs no worker or issuer role.
CREATE FUNCTION polygon.recent_confirmed_buys_v1(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE auth jsonb; sid uuid; result jsonb; pinned record; source demo_delivery.pair_live_sources;
        purchase record; archived record; displayed jsonb; amounts record; posting jsonb;
        title text; outcome text;
BEGIN
 IF current_setting('transaction_isolation')<>'serializable' THEN RETURN polygon.err('SERVICE_UNAVAILABLE'); END IF;
 IF polygon.exact_keys(p,ARRAY['auth','session_id']) IS DISTINCT FROM true
   OR polygon_live_activity.uuid_value(p->'session_id') IS DISTINCT FROM true
 THEN RETURN polygon.err('INVALID_REQUEST',400); END IF;
 auth:=polygon.guard(p->'auth');
 IF auth->>'http' IS DISTINCT FROM '200' THEN RETURN auth; END IF;
 sid:=(p->>'session_id')::uuid;
 IF sid NOT IN ('2d3c94e5-31f0-42fb-a93e-0b822f602cc1'::uuid,'a43fb6ea-3855-4dc2-a43e-dfabad9887f1'::uuid)
    OR NOT EXISTS(SELECT FROM polygon.paper_sessions a WHERE a.id=sid AND a.user_id=(auth->>'user_id')::uuid)
 THEN RETURN polygon.err('RESOURCE_NOT_FOUND',404); END IF;
 IF NOT EXISTS(SELECT FROM polygon_prefix_replay.fresh_epoch_installation cfg WHERE cfg.singleton
    AND polygon_prefix_replay.dedicated_scope_valid(cfg.cluster_id))
    OR polygon.session_valid(sid) IS DISTINCT FROM true
 THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
 result:=jsonb_build_object('http',200,'schemaVersion','paper-recent-confirmed-buys-v1','sessionId',sid,'recentConfirmed','[]'::jsonb);

 SELECT s.* INTO pinned
 FROM polygon_prefix_replay.fresh_epoch_installation cfg
 JOIN polygon_prefix_replay.dedicated_signal_window w ON (w.singleton,w.cluster_id)=(cfg.singleton,cfg.cluster_id)
 JOIN polygon_prefix_replay.dedicated_signal_pin pin ON w.singleton=pin.singleton
 JOIN demo_delivery.signals s ON (s.id,s.execution_key,s.payload,s.occurred_at,s.expires_at)=
      (pin.signal_id,pin.execution_key,pin.source_payload,pin.occurred_at,pin.expires_at)
 JOIN polygon_prefix_replay.fresh_epoch_signals es ON (es.signal_id,es.execution_key,es.source_payload)=(s.id,s.execution_key,s.payload)
 JOIN polygon_prefix_replay.fresh_source_epochs e ON (e.id,e.wallet,e.source_run)=(es.epoch_id,es.wallet,es.source_run)
 WHERE cfg.singleton AND s.venue='polymarket' AND s.trader_key=e.wallet
    AND s.payload->>'kind'='polygon-finalized-buy' AND s.payload#>>'{log,side}'='BUY'
    AND es.height>e.anchor_height AND s.occurred_at>=w.armed_at AND s.expires_at<=w.until_at
    AND polygon_prefix_replay.fresh_epoch_canonical_run(sid,s.id)=e.source_run
    AND demo_delivery.pair_live_canonical(sid,s.id) IS TRUE;
 IF NOT FOUND THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;

 SELECT * INTO source FROM demo_delivery.pair_live_sources f WHERE (f.session_id,f.signal_id)=(sid,pinned.id);
 IF NOT FOUND THEN RETURN result; END IF;
 IF (source.execution_key,source.header,source.raw_log) IS DISTINCT FROM
    (pinned.execution_key,pinned.payload->'header',pinned.payload->'log')
 THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
 SELECT i.id AS intent_id,i.pair_live_signal_id,i.condition_id,i.token_id,e.id AS execution_id,e.command_id,
        e.version,e.settled_at,r.result AS receipt_body,o.payload AS outbox_body,
        old.data AS before_data,snap.id AS snapshot_id,snap.data AS snapshot_data,
        j.finished_at,j.finish_reason,j.lease_token,j.lease_until,
        q.quote#>'{estimate,evidence,sourceProof,marketBinding}' AS market_binding
 INTO purchase
 FROM live_buy_core.intents i
 JOIN live_buy_core.executions e ON (e.session_id,e.intent_id)=(i.session_id,i.id)
 LEFT JOIN live_buy_core.receipts r ON (r.session_id,r.intent_id,r.command_id,r.version,r.kind)=
      (e.session_id,e.intent_id,e.command_id,e.version,'settle')
 LEFT JOIN live_buy_core.outbox o ON (o.session_id,o.command_id)=(r.session_id,r.command_id)
 LEFT JOIN live_buy_core.snapshots snap ON (snap.session_id,snap.version)=(e.session_id,e.version)
 LEFT JOIN live_buy_core.snapshots old ON (old.session_id,old.version)=(i.session_id,i.version-1)
 LEFT JOIN demo_delivery.jobs j ON (j.session_id,j.signal_id)=(i.session_id,pinned.id)
 LEFT JOIN polygon_buy.commands c ON (c.session_id,c.command_id)=(e.session_id,e.command_id)
 LEFT JOIN polygon_buy.verified_quotes q ON (q.session_id,q.settle_id)=(c.session_id,c.admission_id)
    AND q.quote->>'observationId'=source.observation_id::text AND q.quote->'normalizedLog'=source.raw_log
    AND q.quote#>>'{estimate,evidence,sourceProof,signalId}'=pinned.id::text
 WHERE (i.session_id,i.observation_id)=(sid,source.observation_id);
 IF NOT FOUND THEN RETURN result; END IF;
 IF purchase.pair_live_signal_id IS DISTINCT FROM pinned.id OR purchase.condition_id !~ '^0x[0-9a-f]{64}$'
    OR purchase.token_id IS DISTINCT FROM source.raw_log->>'tokenId'
    OR purchase.receipt_body IS NULL OR purchase.outbox_body IS DISTINCT FROM purchase.receipt_body
    OR (purchase.receipt_body->>'schemaVersion',purchase.receipt_body->>'sessionId',purchase.receipt_body->>'kind',
        purchase.receipt_body->>'intentId',purchase.receipt_body->>'executionId',purchase.receipt_body->>'commandId',
        purchase.receipt_body->>'version',purchase.receipt_body->'state') IS DISTINCT FROM
       ('paper-buy-core-result-v1',sid::text,'settle',purchase.intent_id::text,purchase.execution_id::text,
        purchase.command_id::text,purchase.version::text,purchase.snapshot_data)
    OR purchase.snapshot_id IS NULL OR purchase.before_data IS NULL
    OR purchase.finish_reason IS DISTINCT FROM 'acknowledged' OR purchase.finished_at IS NULL
    OR purchase.lease_token IS NOT NULL OR purchase.lease_until IS NOT NULL
    OR purchase.finished_at<purchase.settled_at OR purchase.settled_at<pinned.occurred_at
    OR purchase.settled_at>pinned.expires_at
 THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;

 -- Suppress this row only when the archive can project the exact same
 -- execution under its real observation sequence. Conflicts fail closed.
 SELECT ob AS observation,d AS decision,
        ob.sequence<=st.high_watermark AS visible,
        (ob.classification,ob.raw_log,ob.header) IS NOT DISTINCT FROM
            ('accepted',source.raw_log,source.header) AS matches
 INTO archived
 FROM polygon_live_activity.observations ob
 LEFT JOIN polygon_live_activity.decisions d ON (d.session_id,d.observation_id,d.sequence)=(ob.session_id,ob.id,ob.sequence)
 LEFT JOIN polygon_live_activity.stream st ON st.session_id=ob.session_id
 WHERE (ob.session_id,ob.id)=(sid,source.observation_id);
 IF FOUND THEN
   IF archived.matches IS DISTINCT FROM true OR archived.visible IS DISTINCT FROM true
      OR (archived.decision).id IS NULL
   THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
   displayed:=polygon_buy.item(archived.observation,archived.decision);
   IF (displayed#>>'{decision,status}',displayed#>>'{decision,copy,executionId}') IS DISTINCT FROM
       ('filled',purchase.execution_id::text)
   THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
   RETURN result;
 END IF;

 SELECT count(*) n,live_buy_core.sumq(f.net) quantity,live_buy_core.sumq(f.notional) notional,
        live_buy_core.sumq(f.cash_fee) cash_fee,live_buy_core.sumq(f.quantity_fee) quantity_fee
 INTO amounts FROM live_buy_core.fills f WHERE (f.session_id,f.intent_id)=(sid,purchase.intent_id);
 SELECT amount INTO posting FROM live_buy_core.journal_entries
 WHERE (session_id,intent_id,asset,account)=(sid,purchase.intent_id,'virtual_USD','paper_cash');
 IF amounts.n<1 OR posting IS NULL
    OR posting IS DISTINCT FROM live_buy_core.negq(live_buy_core.addq(amounts.notional,amounts.cash_fee))
    OR posting IS DISTINCT FROM live_buy_core.subq(purchase.snapshot_data->'cash',purchase.before_data->'cash')
 THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
 IF (purchase.market_binding->>'conditionId',purchase.market_binding->>'tokenId')=(purchase.condition_id,purchase.token_id)
    AND jsonb_typeof(purchase.market_binding->'marketTitle')='string'
    AND length(btrim(purchase.market_binding->>'marketTitle')) BETWEEN 1 AND 2048
    AND purchase.market_binding->>'marketTitle' !~ '[[:cntrl:]]'
    AND jsonb_typeof(purchase.market_binding->'outcome')='string'
    AND length(btrim(purchase.market_binding->>'outcome')) BETWEEN 1 AND 256
    AND purchase.market_binding->>'outcome' !~ '[[:cntrl:]]'
 THEN title:=purchase.market_binding->>'marketTitle'; outcome:=purchase.market_binding->>'outcome'; END IF;
 RETURN result||jsonb_build_object('recentConfirmed',jsonb_build_array(jsonb_build_object(
    'kind','virtual_purchase','venue','polymarket','executionId',purchase.execution_id,
    'settledAt',v00_session.utc(purchase.settled_at),'snapshotId',purchase.snapshot_id,'snapshotVersion',purchase.version::text,
    'conditionId',purchase.condition_id,'tokenId',purchase.token_id,'marketTitle',title,'outcome',outcome,
    'quantity',amounts.quantity,'notional',amounts.notional,'cashFee',amounts.cash_fee,'quantityFee',amounts.quantity_fee,
    'cashDebited',live_buy_core.negq(posting),'unit','virtual_USD')));
END $$;
REVOKE ALL ON FUNCTION polygon.recent_confirmed_buys_v1(jsonb) FROM PUBLIC,polygon_executor;
GRANT EXECUTE ON FUNCTION polygon.recent_confirmed_buys_v1(jsonb) TO polygon_executor;
COMMIT;
