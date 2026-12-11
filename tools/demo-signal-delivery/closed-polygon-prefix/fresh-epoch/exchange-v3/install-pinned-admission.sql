-- In the sealed one-signal window, archive-only predecessors do not delay admission.
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL SERIALIZABLE;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='55s';

DO $install$
DECLARE
 prior regprocedure := 'demo_delivery.pair_live_prior_blocks(uuid,bigint)'::regprocedure;
 definition text;
 source text;
 old_rule constant text := $old$
 OR (s.expires_at>statement_timestamp() AND NOT EXISTS ($old$;
 new_rule constant text := $new$
 OR (s.expires_at>statement_timestamp()
     AND NOT (
       j.lease_token IS NULL AND j.lease_until IS NULL
       AND EXISTS (
         SELECT FROM polygon_prefix_replay.fresh_epoch_signals selected
         JOIN polygon_prefix_replay.fresh_epoch_signals earlier
           ON (earlier.epoch_id,earlier.wallet,earlier.source_run)=(selected.epoch_id,selected.wallet,selected.source_run)
         WHERE selected.signal_id=sig AND earlier.signal_id=j.signal_id
           AND earlier.source_payload=s.payload
           AND (SELECT permitted FROM pinned_window) IS TRUE
       )
     )
     AND NOT EXISTS ($new$;
BEGIN
 IF session_user<>'postgres'
  OR polygon_prefix_replay.dedicated_scope_valid('7716872950267547674') IS DISTINCT FROM true
  OR EXISTS(SELECT FROM polygon_prefix_replay.dedicated_signal_window)
  OR EXISTS(SELECT FROM pg_roles WHERE rolcanlogin AND rolname<>'postgres')
  OR (SELECT count(*) FROM polygon_prefix_replay.sessions x
        WHERE x.certificate=polygon_prefix_replay.current_stamp(x.sid))<>2
 THEN RAISE EXCEPTION 'Expected the sealed two-session validation database'; END IF;

 SELECT prosrc INTO STRICT source FROM pg_proc WHERE oid=prior;
 IF encode(sha256(convert_to(source,'UTF8')),'hex')<>'6e9c3a73455ea76b4524cd1a00004db5a0139cbecdc99391effa31b06a3c42a3'
    OR cardinality(string_to_array(source,old_rule))<>2
 THEN RAISE EXCEPTION 'Unexpected predecessor rule'; END IF;
 definition:=pg_get_functiondef(prior);
 definition:=replace(definition,source,replace(replace(source,old_rule,new_rule),
  E'\n SELECT EXISTS (',
  E'\n WITH pinned_window AS MATERIALIZED (\n  SELECT polygon_prefix_replay.dedicated_signal_allowed(sid,sig) AS permitted\n )\n SELECT EXISTS ('));
 EXECUTE definition;
END $install$;

\if :apply
DO $revalidate$
DECLARE s uuid;
BEGIN
 PERFORM polygon_prefix_replay.approve_fixture('096a2f36aa530ef5b4b755cf619557a6e3fe5b3d2bf7db414e0e9924452e2d69');
 FOR s IN SELECT sid FROM polygon_prefix_replay.sessions ORDER BY sid LOOP
  IF polygon_prefix_replay.refresh(s) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'Archive certificate refresh failed'; END IF;
 END LOOP;
END $revalidate$;
COMMIT;
\else
ROLLBACK;
\endif
