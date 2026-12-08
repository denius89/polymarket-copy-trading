 END LOOP;
 -- Every execution or cash posting attributed to this fresh epoch must appear
 -- in the proven projection, even if its active pin has since been cleared.
 IF EXISTS (
   SELECT FROM live_buy_core.intents i
   LEFT JOIN live_buy_core.executions e ON (e.session_id,e.intent_id)=(i.session_id,i.id)
   WHERE i.session_id=sid
     AND EXISTS (
       SELECT FROM polygon_prefix_replay.fresh_epoch_signals x
       WHERE x.signal_id=i.pair_live_signal_id OR EXISTS (
         SELECT FROM demo_delivery.pair_live_sources f
         WHERE (f.session_id,f.signal_id,f.observation_id)=(sid,x.signal_id,i.observation_id)))
     AND (e.id IS NOT NULL OR EXISTS(
       SELECT FROM live_buy_core.journal_entries j
       WHERE (j.session_id,j.intent_id,j.asset,j.account)=(sid,i.id,'virtual_USD','paper_cash')))
     AND (e.id IS NULL OR NOT e.id=ANY(execution_ids))
 ) THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
 RETURN result||jsonb_build_object('account',projected_account,'recentConfirmed',(
   SELECT COALESCE(jsonb_agg(item.body ORDER BY item.body->>'settledAt' DESC,item.body->>'executionId'),'[]'::jsonb)
   FROM jsonb_array_elements(recent_rows) item(body)));
