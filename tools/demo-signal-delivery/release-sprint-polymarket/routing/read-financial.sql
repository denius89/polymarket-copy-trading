-- Install only on a closed financial database with the composed paper reader.
BEGIN;
SET LOCAL search_path = pg_catalog;
CREATE FUNCTION polygon.pm_routed_session_v1(p jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE s polygon.paper_sessions; labels jsonb;
BEGIN
    IF current_setting('transaction_isolation') <> 'serializable'
       OR current_setting('transaction_read_only') <> 'on'
       OR pm_route.matches((p->>'ledger_id')::uuid,(p->>'session_id')::uuid,(p->>'owner_id')::uuid) IS DISTINCT FROM true
    THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
    SELECT * INTO s FROM polygon.paper_sessions
      WHERE (id,user_id) = ((p->>'session_id')::uuid,(p->>'owner_id')::uuid);
    IF s.id IS NULL OR polygon.session_valid(s.id) IS DISTINCT FROM true OR NOT EXISTS (
        SELECT FROM polygon_buy.bindings b JOIN polygon_live_activity.release_record r ON r.run_id = b.run_id
        WHERE b.session_id=s.id AND r.singleton AND r.database_name=current_database()
          AND r.database_oid=polygon_buy.database_oid()
    ) THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
    IF s.version=1 THEN
        RETURN jsonb_build_object('http',200,'session',polygon.session_body(s));
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'conditionId',label.condition_id,'tokenId',label.token_id,
        'marketTitle',label.trade->>'marketTitle','outcome',label.trade->>'outcome'
    )), '[]'::jsonb) INTO labels
    FROM (
        SELECT DISTINCT ON (i.condition_id,i.token_id) i.condition_id,i.token_id,
            polygon_buy.item(o,d)->'trade' AS trade
        FROM live_buy_core.positions position
        JOIN live_buy_core.intents i USING (session_id,condition_id,token_id)
        JOIN live_buy_core.executions e ON (e.session_id,e.intent_id)=(i.session_id,i.id)
        JOIN polygon_live_activity.observations o ON (o.session_id,o.id)=(i.session_id,i.observation_id)
        JOIN polygon_live_activity.decisions d ON (d.session_id,d.observation_id)=(o.session_id,o.id)
        WHERE position.session_id=s.id AND live_buy_core.positive(position.quantity)
        ORDER BY i.condition_id,i.token_id,i.version DESC
    ) label
    WHERE label.trade->>'marketTitle' IS NOT NULL AND label.trade->>'outcome' IS NOT NULL;
    RETURN jsonb_build_object('http',200,'positionLabels',labels) || polygon_buy.body(s.id);
END
$$;

-- Reuse the stock projection and its integrity checks. Only the authenticated
-- caller boundary changes. Refuse an unreviewed archive projection revision.
DO $projection$
DECLARE source text;
    marker constant text := 'a:=polygon.guard(p->''auth'');IF a->>''http''<>''200'' THEN RETURN a; END IF;';
BEGIN
    SELECT prosrc INTO STRICT source FROM pg_proc WHERE oid='polygon.buy_activity_read_v1(jsonb)'::regprocedure;
    IF encode(sha256(convert_to(source,'UTF8')),'hex') <> '6bbe9f73b6130a2be4d0d5f1cf1d75b5d4515274dd093bf959ee0efa60d4ad61'
       OR cardinality(string_to_array(source,marker)) <> 2
    THEN RAISE EXCEPTION 'Unreviewed Polymarket activity projection'; END IF;
    source := replace(source, 'ARRAY[''auth'',''session_id'',''after_sequence'',''limit'']',
                              'ARRAY[''ledger_id'',''owner_id'',''session_id'',''after_sequence'',''limit'']');
    source := replace(source,
        'OR NOT polygon_live_activity.uint(p->''after_sequence'')',
        'OR (p->>''after_sequence'' IS DISTINCT FROM ''latest'' AND NOT polygon_live_activity.uint(p->''after_sequence''))');
    source := replace(source, 'IF (p->>''after_sequence'')::numeric>9223372036854775807',
        'IF (CASE WHEN p->>''after_sequence''=''latest'' THEN false ELSE (p->>''after_sequence'')::numeric>9223372036854775807 END)');
    source := replace(source, 'after_seq:=(p->>''after_sequence'')::bigint;',
        'after_seq:=CASE WHEN p->>''after_sequence''=''latest'' THEN 0 ELSE (p->>''after_sequence'')::bigint END;');
    source := replace(source, 'water:=COALESCE(st.high_watermark,0);',
        'water:=COALESCE(st.high_watermark,0); IF p->>''after_sequence''=''latest'' THEN after_seq:=GREATEST(0,water-lim); END IF;');
    source := replace(source, marker, $guard$
        IF current_setting('transaction_read_only') <> 'on'
           OR pm_route.matches((p->>'ledger_id')::uuid,(p->>'session_id')::uuid,(p->>'owner_id')::uuid) IS DISTINCT FROM true
           OR NOT EXISTS (SELECT FROM polygon_buy.bindings WHERE session_id=(p->>'session_id')::uuid)
        THEN RETURN polygon.err('RECORD_UNAVAILABLE'); END IF;
        a:=jsonb_build_object('user_id',p->>'owner_id');
    $guard$);
    EXECUTE format('CREATE FUNCTION polygon.pm_routed_activity_v1(p jsonb) RETURNS jsonb
        LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS %L',source);
END
$projection$;
REVOKE ALL ON FUNCTION polygon.pm_routed_session_v1(jsonb),polygon.pm_routed_activity_v1(jsonb)
    FROM PUBLIC,polygon_executor;
-- Grant these two functions only to the operator's peer-authenticated reader.
COMMIT;
