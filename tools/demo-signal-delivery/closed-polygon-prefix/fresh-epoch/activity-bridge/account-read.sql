 -- Use the dedicated ledger from the same serializable snapshot as Activity.
 account_state:=live_buy_core.read_state(sid);
 IF (account_state->>'schemaVersion',account_state->>'sessionId') IS DISTINCT FROM
       ('paper-buy-core-state-v1',sid::text)
   OR polygon_live_activity.uuid_value(account_state->'snapshotId') IS DISTINCT FROM true
   OR polygon.version_text(account_state->>'version') IS DISTINCT FROM true
   OR live_buy_core.nonnegative(account_state->'cash') IS DISTINCT FROM true
   OR live_buy_core.nonnegative(account_state->'freeCash') IS DISTINCT FROM true
   OR live_buy_core.nonnegative(account_state->'reservedCash') IS DISTINCT FROM true
   OR live_buy_core.nonnegative(account_state->'cashExpenses') IS DISTINCT FROM true
   OR live_buy_core.addq(account_state->'freeCash',account_state->'reservedCash')
       IS DISTINCT FROM account_state->'cash'
   OR jsonb_typeof(account_state->'positions') IS DISTINCT FROM 'array'
 THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
 IF jsonb_array_length(account_state->'positions')>200
   OR EXISTS (SELECT FROM jsonb_array_elements(account_state->'positions') q(p)
      WHERE COALESCE(q.p->>'conditionId' ~ '^0x[0-9a-f]{64}$',false) IS DISTINCT FROM true
        OR COALESCE(q.p->>'tokenId' ~ '^[1-9][0-9]{0,77}$',false) IS DISTINCT FROM true
        OR live_buy_core.nonnegative(q.p->'quantity') IS DISTINCT FROM true
        OR live_buy_core.nonnegative(q.p->'cost') IS DISTINCT FROM true
        OR live_buy_core.nonnegative(q.p->'reserved') IS DISTINCT FROM true)
   OR EXISTS (SELECT FROM jsonb_array_elements(account_state->'positions') q(p)
      GROUP BY q.p->>'conditionId',q.p->>'tokenId' HAVING count(*)>1)
 THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
 projected_account:=jsonb_build_object(
   'snapshotId',account_state->'snapshotId','snapshotVersion',account_state->'version',
   'cash',account_state->'cash','available',account_state->'freeCash','reserved',account_state->'reservedCash',
   'cashExpenses',account_state->'cashExpenses',
   'positions',(SELECT COALESCE(jsonb_agg(
      jsonb_build_object('conditionId',q.p->'conditionId','tokenId',q.p->'tokenId',
        'quantity',q.p->'quantity','cost',q.p->'cost','reserved',q.p->'reserved',
        'marketTitle',market.title,'outcome',market.outcome)
      ORDER BY q.sort),'[]'::jsonb)
     FROM jsonb_array_elements(account_state->'positions') WITH ORDINALITY q(p,sort)
     LEFT JOIN LATERAL (
       SELECT t.item#>>'{trade,marketTitle}' title,t.item#>>'{trade,outcome}' outcome
       FROM live_buy_core.intents i
       JOIN live_buy_core.executions e ON (e.session_id,e.intent_id)=(i.session_id,i.id)
       JOIN polygon_live_activity.observations o ON (o.session_id,o.id)=(i.session_id,i.observation_id)
       JOIN polygon_live_activity.decisions d ON (d.session_id,d.observation_id,d.sequence)=(o.session_id,o.id,o.sequence)
       CROSS JOIN LATERAL (SELECT polygon_buy.item(o,d) item) t
       WHERE i.session_id=sid AND (i.condition_id,i.token_id)=(q.p->>'conditionId',q.p->>'tokenId')
         AND (t.item#>>'{decision,status}',t.item#>>'{decision,copy,executionId}')=('filled',e.id::text)
         AND (t.item#>>'{trade,conditionId}',t.item#>>'{trade,tokenId}')=(i.condition_id,i.token_id)
         AND length(btrim(t.item#>>'{trade,marketTitle}')) BETWEEN 1 AND 2048
         AND t.item#>>'{trade,marketTitle}' !~ '[[:cntrl:]]'
         AND length(btrim(t.item#>>'{trade,outcome}')) BETWEEN 1 AND 256
         AND t.item#>>'{trade,outcome}' !~ '[[:cntrl:]]'
       ORDER BY e.version DESC LIMIT 1
     ) market ON true
     WHERE q.p#>>'{quantity,n}'<>'0' OR q.p#>>'{reserved,n}'<>'0'));
