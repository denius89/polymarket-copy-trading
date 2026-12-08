
BEGIN
 IF session_user<>'polygon_pair_activity_reader' OR current_setting('transaction_isolation')<>'serializable'
   OR current_setting('transaction_read_only')<>'on' OR inet_server_addr() IS NOT NULL
 THEN RETURN polygon.err('ACCESS_DENIED',403); END IF;
 IF sid IS NULL OR owner_id IS NULL
   OR sid NOT IN ('2d3c94e5-31f0-42fb-a93e-0b822f602cc1'::uuid,'a43fb6ea-3855-4dc2-a43e-dfabad9887f1'::uuid)
   OR NOT EXISTS (SELECT FROM polygon.paper_sessions s JOIN polygon.venues v ON v.id=s.venue_id
      WHERE (s.id,s.user_id)=(sid,owner_id) AND v.code='polymarket')
 THEN RETURN polygon.err('RESOURCE_NOT_FOUND',404); END IF;
