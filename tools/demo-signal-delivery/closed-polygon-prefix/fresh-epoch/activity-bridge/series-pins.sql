 FOR evidence IN
    SELECT p.signal_id, w.cluster_id, to_jsonb(w) AS window_evidence, to_jsonb(p) AS pin_evidence,
           false AS retired, NULL::timestamptz AS retired_at,
           NULL::jsonb AS source_checkpoint, NULL::jsonb AS archive_checkpoint
    FROM polygon_prefix_replay.dedicated_signal_pin p
    LEFT JOIN polygon_prefix_replay.dedicated_signal_window w USING(singleton)
    UNION ALL
    SELECT d.signal_id,d.cluster_id,d.window_evidence,d.pin_evidence,
           true,d.retired_at,d.source_checkpoint,d.archive_checkpoint
    FROM polygon_prefix_replay.dedicated_closed_pin_receipts d
    ORDER BY signal_id
 LOOP
   IF evidence.signal_id=ANY(signal_ids)
      OR polygon.exact_keys(evidence.window_evidence,ARRAY['singleton','cluster_id','armed_at','until_at']) IS DISTINCT FROM true
      OR polygon.exact_keys(evidence.pin_evidence,ARRAY['singleton','signal_id','execution_key','source_payload','occurred_at','expires_at']) IS DISTINCT FROM true
   THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
   signal_ids:=array_append(signal_ids,evidence.signal_id);
   SELECT s.* INTO pinned
   FROM polygon_prefix_replay.fresh_epoch_installation cfg
   CROSS JOIN LATERAL jsonb_populate_record(NULL::polygon_prefix_replay.dedicated_signal_window,evidence.window_evidence) w
   CROSS JOIN LATERAL jsonb_populate_record(NULL::polygon_prefix_replay.dedicated_signal_pin,evidence.pin_evidence) pin
   JOIN demo_delivery.signals s ON (s.id,s.execution_key,s.payload,s.occurred_at,s.expires_at)=
       (pin.signal_id,pin.execution_key,pin.source_payload,pin.occurred_at,pin.expires_at)
   JOIN polygon_prefix_replay.fresh_epoch_signals es ON (es.signal_id,es.execution_key,es.source_payload)=(s.id,s.execution_key,s.payload)
   JOIN polygon_prefix_replay.fresh_source_epochs e ON (e.id,e.wallet,e.source_run)=(es.epoch_id,es.wallet,es.source_run)
   LEFT JOIN LATERAL jsonb_populate_record(NULL::demo_delivery.fresh_polygon_cursors,evidence.source_checkpoint) fresh
       ON evidence.retired
   LEFT JOIN LATERAL jsonb_populate_record(NULL::demo_delivery.fresh_polygon_cursors,evidence.archive_checkpoint) archive
       ON evidence.retired
   WHERE cfg.singleton AND cfg.cluster_id=w.cluster_id AND cfg.cluster_id=evidence.cluster_id
      AND w.singleton AND pin.singleton AND s.id=evidence.signal_id
      AND s.venue='polymarket' AND s.trader_key=e.wallet
      AND s.payload->>'kind'='polygon-finalized-buy' AND s.payload#>>'{log,side}'='BUY'
      AND es.height>e.anchor_height AND s.occurred_at>=w.armed_at AND s.expires_at<=w.until_at
      AND s.expires_at=s.occurred_at+interval '30 seconds'
      AND w.until_at BETWEEN w.armed_at+interval '30 seconds' AND w.armed_at+interval '30 minutes'
      AND polygon_prefix_replay.fresh_epoch_canonical_run(sid,s.id)=e.source_run
      AND demo_delivery.pair_live_canonical(sid,s.id) IS TRUE
      AND (NOT evidence.retired OR (
        evidence.retired_at>=s.expires_at
        AND (fresh.wallet,fresh.run_id,fresh.start_block,fresh.start_hash)=(e.wallet,e.source_run,e.anchor_height,e.anchor_hash)
        AND fresh.height>=es.height
        AND (archive.wallet,archive.run_id)=(e.wallet,e.release_run)
        AND archive.height>=e.original_height));
   IF NOT FOUND THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
