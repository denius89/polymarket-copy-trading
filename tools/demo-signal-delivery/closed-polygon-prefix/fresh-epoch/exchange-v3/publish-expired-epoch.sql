-- Only the isolated publisher may retain already expired ranges, with all
-- finance roles disabled. Reuse the stock evidence and deduplication checks.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='55s';

DO $install$
DECLARE f regprocedure:='polygon_prefix_replay.publish_fresh_epoch_range(uuid,jsonb)'::regprocedure;
 def text; first_guard text; last_guard text; replacement text;
BEGIN
 IF session_user<>'postgres'
 OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
 OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_window)
 OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_pin)
 OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
 OR (SELECT encode(sha256(convert_to(prosrc,'UTF8')),'hex') FROM pg_proc WHERE oid=f)
      IS DISTINCT FROM 'd76864df343947bbd4998ef54d71a2e22e235bf8bcb75703a62cfa5988569018'
 THEN RAISE EXCEPTION 'Unexpected isolated history scope'; END IF;
 def:=replace(pg_get_functiondef(f),'FUNCTION polygon_prefix_replay.publish_fresh_epoch_range(',
                                   'FUNCTION polygon_prefix_replay.publish_expired_epoch_range(');
 first_guard:=$old$ -- Pinning takes FOR UPDATE on this same row. Its acknowledgement seals future publication.
 SELECT * INTO w FROM polygon_prefix_replay.dedicated_signal_window WHERE singleton FOR SHARE;
 IF w.singleton IS DISTINCT FROM true OR clock_timestamp()>=w.until_at OR w.armed_at<e.registered_at
    OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_pin)
 THEN RAISE EXCEPTION 'The dedicated window is closed or already pinned' USING ERRCODE='55000'; END IF;$old$;
 last_guard:=$old$ IF clock_timestamp()>=w.until_at OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_pin) THEN
    RAISE EXCEPTION 'Dedicated window closed during the publication' USING ERRCODE='40001'; END IF;$old$;
 replacement:=$safe$ LOCK TABLE polygon_prefix_replay.dedicated_signal_window IN SHARE MODE;
 LOCK TABLE polygon_prefix_replay.dedicated_signal_pin IN SHARE MODE;
 IF EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_window)
    OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_pin)
    OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname NOT IN ('postgres',session_user))
    OR EXISTS(SELECT FROM jsonb_array_elements(blocks) b
              WHERE CASE WHEN pg_input_is_valid(b#>>'{header,timestampSeconds}','bigint')
                         THEN to_timestamp((b#>>'{header,timestampSeconds}')::bigint)+interval '30 seconds'>statement_timestamp()
                         ELSE true END)
 THEN RAISE EXCEPTION 'Only already expired ranges are allowed without a live window' USING ERRCODE='55000'; END IF;$safe$;
 IF cardinality(string_to_array(def,first_guard))<>2 OR cardinality(string_to_array(def,last_guard))<>2
 THEN RAISE EXCEPTION 'Unexpected window guard'; END IF;
 EXECUTE replace(replace(def,first_guard,replacement),last_guard,'');
END $install$;
REVOKE ALL ON FUNCTION polygon_prefix_replay.publish_expired_epoch_range(uuid,jsonb) FROM PUBLIC,polygon_executor;
GRANT EXECUTE ON FUNCTION polygon_prefix_replay.publish_expired_epoch_range(uuid,jsonb)
 TO polygon_epoch_publisher_f48ba14d546d48a2994bded1559020ef;

DO $verify$
DECLARE s uuid;
BEGIN
 PERFORM polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
 FOR s IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
  IF polygon_prefix_replay.refresh(s) IS DISTINCT FROM true OR live_buy_core.valid(s) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'Historical account did not revalidate'; END IF;
 END LOOP;
END $verify$;
\if :apply
COMMIT;
\else
ROLLBACK;
\endif
