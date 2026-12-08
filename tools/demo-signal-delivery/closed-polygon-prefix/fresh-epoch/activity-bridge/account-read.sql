 -- Use the dedicated ledger from the same serializable snapshot as Activity.
 account_state:=live_buy_core.read_state(sid);
 IF (account_state->>'schemaVersion',account_state->>'sessionId') IS DISTINCT FROM
       ('paper-buy-core-state-v1',sid::text)
   OR polygon_live_activity.uuid_value(account_state->'snapshotId') IS DISTINCT FROM true
   OR polygon.version_text(account_state->>'version') IS DISTINCT FROM true
   OR live_buy_core.nonnegative(account_state->'cash') IS DISTINCT FROM true
   OR live_buy_core.nonnegative(account_state->'freeCash') IS DISTINCT FROM true
   OR live_buy_core.nonnegative(account_state->'reservedCash') IS DISTINCT FROM true
   OR live_buy_core.addq(account_state->'freeCash',account_state->'reservedCash')
       IS DISTINCT FROM account_state->'cash'
   OR jsonb_typeof(account_state->'positions') IS DISTINCT FROM 'array'
 THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
 IF jsonb_array_length(account_state->'positions')>200
   OR EXISTS (SELECT FROM jsonb_array_elements(account_state->'positions') q(p)
      WHERE COALESCE(q.p->>'conditionId' ~ '^0x[0-9a-f]{64}$',false) IS DISTINCT FROM true
        OR COALESCE(q.p->>'tokenId' ~ '^[1-9][0-9]{0,77}$',false) IS DISTINCT FROM true
        OR live_buy_core.nonnegative(q.p->'quantity') IS DISTINCT FROM true)
   OR EXISTS (SELECT FROM jsonb_array_elements(account_state->'positions') q(p)
      GROUP BY q.p->>'conditionId',q.p->>'tokenId' HAVING count(*)>1)
 THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
 projected_account:=jsonb_build_object(
   'snapshotId',account_state->'snapshotId','snapshotVersion',account_state->'version',
   'cash',account_state->'cash','available',account_state->'freeCash','reserved',account_state->'reservedCash',
   'positions',(SELECT COALESCE(jsonb_agg(
      jsonb_build_object('conditionId',q.p->'conditionId','tokenId',q.p->'tokenId','quantity',q.p->'quantity')
      ORDER BY q.sort),'[]'::jsonb)
     FROM jsonb_array_elements(account_state->'positions') WITH ORDINALITY q(p,sort)
     WHERE q.p#>>'{quantity,n}'<>'0'));
