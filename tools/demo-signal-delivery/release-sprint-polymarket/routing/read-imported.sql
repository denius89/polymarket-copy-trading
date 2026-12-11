-- Reader for an imported core ledger without local authorization tables.
BEGIN;
SET LOCAL search_path=pg_catalog;
CREATE SCHEMA IF NOT EXISTS polygon;
CREATE FUNCTION pm_route.readable_import(p jsonb) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
 SELECT current_setting('transaction_isolation')='serializable'
    AND current_setting('transaction_read_only')='on'
    AND pm_route.matches((p->>'ledger_id')::uuid,(p->>'session_id')::uuid,(p->>'owner_id')::uuid)
    AND EXISTS (SELECT FROM pm_route.c06_finance WHERE session_id=(p->>'session_id')::uuid)
$$;
CREATE FUNCTION polygon.pm_imported_state_v1(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE sid uuid := (p->>'session_id')::uuid; imported pm_route.c06_finance;
  scope live_buy_core.scopes; current_state jsonb; current_version bigint; as_of timestamptz;
  read_at timestamptz:=date_trunc('milliseconds',clock_timestamp()); day date; usage jsonb;
BEGIN
 IF pm_route.readable_import(p) IS DISTINCT FROM true THEN
  RETURN jsonb_build_object('http',503,'reason','RECORD_UNAVAILABLE');
 END IF;
 SELECT * INTO STRICT imported FROM pm_route.c06_finance WHERE session_id=sid;
 SELECT * INTO STRICT scope FROM live_buy_core.scopes WHERE session_id=sid;
 SELECT data,version INTO STRICT current_state,current_version
 FROM live_buy_core.heads JOIN live_buy_core.snapshots USING(session_id,version) WHERE session_id=sid;
 as_of:=live_buy_core.event_time(sid,current_version);
 day:=(read_at AT TIME ZONE scope.timezone_name)::date;
 SELECT value INTO STRICT usage
 FROM jsonb_array_elements(live_buy_core.compute_state_at(sid,current_version,
     (current_state->>'snapshotId')::uuid,read_at)->'daily') WHERE value->>'day'=day::text;
 RETURN jsonb_build_object('http',200,'sessionId',sid,'initialSnapshotId',imported.snapshot_id,
  'settingsId',imported.seed->'settingsId','receiptId',imported.receipt_id,
  'financial',current_state,'asOf',to_char(as_of AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
  'dailyContext',jsonb_build_object('day',day::text,'timezone',scope.timezone_name,'used',usage->'used',
    'reserved',usage->'reserved','limit',scope.daily_limit,
    'nextResetAt',to_char(((day+1)::timestamp AT TIME ZONE scope.timezone_name) AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'asOf',to_char(read_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')));
END
$$;
CREATE FUNCTION polygon.pm_imported_activity_v1(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE sid uuid:=(p->>'session_id')::uuid; after_seq bigint; n bigint;
  maximum integer; items jsonb; next_seq bigint;
BEGIN
 IF pm_route.readable_import(p) IS DISTINCT FROM true THEN
  RETURN jsonb_build_object('http',503,'reason','RECORD_UNAVAILABLE');
 END IF;
 IF jsonb_typeof(p->'limit') IS DISTINCT FROM 'number' OR p->>'limit' !~ '^[0-9]{1,3}$'
   OR (p->>'limit')::integer NOT BETWEEN 1 AND 100
   OR (p->>'after_sequence' IS DISTINCT FROM 'latest' AND (
     (p->>'after_sequence' ~ '^(0|[1-9][0-9]{0,18})$') IS DISTINCT FROM true
     OR pg_input_is_valid(p->>'after_sequence','bigint') IS DISTINCT FROM true))
 THEN RETURN jsonb_build_object('http',400,'reason','INVALID_REQUEST'); END IF;
 maximum:=(p->>'limit')::integer;
 SELECT count(*) INTO n FROM live_buy_core.executions WHERE session_id=sid;
 after_seq:=CASE WHEN p->>'after_sequence'='latest' THEN greatest(0,n-maximum) ELSE (p->>'after_sequence')::bigint END;
 IF after_seq>n THEN RETURN jsonb_build_object('http',400,'reason','INVALID_REQUEST'); END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('executionId',x.id,'sequence',x.seq::text,
    'settledAt',to_char(x.settled_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')) ORDER BY x.seq),'[]'),
    coalesce(max(x.seq),after_seq)
 INTO items,next_seq
 FROM (
  SELECT e.id,e.settled_at,row_number() OVER (ORDER BY e.version) AS seq
  FROM live_buy_core.executions e
  WHERE e.session_id=sid
  ORDER BY e.version OFFSET after_seq LIMIT maximum
 ) x;
 RETURN jsonb_build_object('http',200,'schemaVersion','paper-imported-buy-activity-v1','sessionId',sid,'items',items,
    'page',jsonb_build_object('afterSequence',after_seq::text,'nextAfterSequence',next_seq::text,
      'highWatermark',n::text,'hasMore',next_seq<n));
END
$$;
REVOKE ALL ON FUNCTION pm_route.readable_import(jsonb),polygon.pm_imported_state_v1(jsonb),polygon.pm_imported_activity_v1(jsonb) FROM PUBLIC;
COMMIT;
