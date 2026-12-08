import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
const [pglitePath,installPath]=process.argv.slice(2);
const {PGlite}=await import(pglitePath);
let db;
const a='2d3c94e5-31f0-42fb-a93e-0b822f602cc1',b='a43fb6ea-3855-4dc2-a43e-dfabad9887f1';
const ownerA='44444444-4444-4444-8444-444444444444',ownerB='55555555-5555-4555-8555-555555555555';
const run='66666666-6666-4666-8666-666666666666',release='77777777-7777-4777-8777-777777777777';
const epoch='88888888-8888-4888-8888-888888888888';
const ids=n=>Array.from({length:5},(_,i)=>'99999999-9999-4999-8999-'+String(n*10+i).padStart(12,'0'));

const schema = `
CREATE SCHEMA polygon;
CREATE SCHEMA polygon_prefix_replay;
CREATE SCHEMA demo_delivery;
CREATE SCHEMA polygon_buy;
CREATE SCHEMA polygon_live_activity;
CREATE SCHEMA live_buy_core;
CREATE SCHEMA v00_session;
REVOKE ALL ON SCHEMA polygon,polygon_prefix_replay,demo_delivery,polygon_buy,polygon_live_activity,live_buy_core,v00_session FROM PUBLIC;
CREATE TABLE polygon.venues(id uuid,code text);
CREATE TABLE polygon.paper_sessions(id uuid,user_id uuid,venue_id uuid);
INSERT INTO polygon.venues VALUES ('${ownerA}','polymarket');
INSERT INTO polygon.paper_sessions VALUES ('${a}','${ownerA}','${ownerA}'),('${b}','${ownerB}','${ownerA}');
CREATE FUNCTION polygon.session_valid(uuid) RETURNS boolean LANGUAGE sql STABLE AS $$SELECT true$$;
CREATE FUNCTION polygon.err(text,integer DEFAULT 503) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$SELECT jsonb_build_object('http',$2,'reason',$1)$$;
CREATE FUNCTION polygon.recent_confirmed_buys_v1(jsonb) RETURNS jsonb LANGUAGE sql AS $$SELECT '{}'::jsonb$$;
CREATE FUNCTION polygon_prefix_replay.dedicated_scope_valid(text) RETURNS boolean LANGUAGE sql STABLE AS $$SELECT $1='fixture'$$;
CREATE FUNCTION polygon_prefix_replay.fresh_epoch_canonical_run(uuid,bigint) RETURNS uuid LANGUAGE sql STABLE AS $$SELECT '${run}'::uuid$$;
CREATE FUNCTION demo_delivery.pair_live_canonical(uuid,bigint) RETURNS boolean LANGUAGE sql STABLE AS $$SELECT true$$;
CREATE TABLE polygon_prefix_replay.fresh_epoch_installation(singleton boolean,cluster_id text);
INSERT INTO polygon_prefix_replay.fresh_epoch_installation VALUES (true,'fixture');
CREATE TABLE polygon_prefix_replay.dedicated_signal_window(singleton boolean,cluster_id text,armed_at timestamptz,until_at timestamptz);
CREATE TABLE polygon_prefix_replay.dedicated_signal_pin(singleton boolean,signal_id bigint,execution_key text,source_payload jsonb,occurred_at timestamptz,expires_at timestamptz);
CREATE TABLE polygon_prefix_replay.fresh_epoch_signals(signal_id bigint,execution_key text,source_payload jsonb,epoch_id uuid,wallet text,source_run uuid,height bigint);
CREATE TABLE polygon_prefix_replay.fresh_source_epochs(id uuid,wallet text,source_run uuid,anchor_height bigint,release_run uuid,anchor_hash text,original_height bigint);
INSERT INTO polygon_prefix_replay.fresh_source_epochs VALUES ('${epoch}','wallet','${run}',101,'${release}','anchor',100);
CREATE TABLE polygon_prefix_replay.dedicated_closed_pin_receipts(signal_id bigint,cluster_id text,retired_at timestamptz,window_evidence jsonb,pin_evidence jsonb,source_checkpoint jsonb,archive_checkpoint jsonb);
CREATE FUNCTION polygon_prefix_replay.dedicated_keep_signal() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN RAISE EXCEPTION 'fixture immutable'; END$$;
CREATE TRIGGER immutable_closed_pin_receipts BEFORE UPDATE OR DELETE OR TRUNCATE
 ON polygon_prefix_replay.dedicated_closed_pin_receipts FOR EACH STATEMENT
 EXECUTE FUNCTION polygon_prefix_replay.dedicated_keep_signal();
ALTER TABLE polygon_prefix_replay.dedicated_closed_pin_receipts ENABLE ALWAYS TRIGGER immutable_closed_pin_receipts;
CREATE FUNCTION polygon.exact_keys(value jsonb, keys text[]) RETURNS boolean LANGUAGE sql AS $$
 SELECT jsonb_typeof(value)='object' AND (SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(value) k)=(SELECT array_agg(k ORDER BY k) FROM unnest(keys) k)
$$;
CREATE TABLE demo_delivery.signals(id bigint,execution_key text,payload jsonb,occurred_at timestamptz,expires_at timestamptz,venue text,trader_key text);
CREATE TABLE demo_delivery.fresh_polygon_cursors(wallet text,run_id uuid,start_block bigint,start_hash text,height bigint);
CREATE TABLE demo_delivery.pair_live_sources(session_id uuid,signal_id bigint,observation_id uuid,execution_key text,header jsonb,raw_log jsonb);
CREATE TABLE demo_delivery.jobs(session_id uuid,signal_id bigint,finished_at timestamptz,finish_reason text,lease_token uuid,lease_until timestamptz);
CREATE TABLE live_buy_core.intents(session_id uuid,id uuid,observation_id uuid,version bigint,condition_id text,token_id text,pair_live_signal_id bigint);
CREATE TABLE live_buy_core.executions(session_id uuid,intent_id uuid,id uuid,command_id uuid,version bigint,settled_at timestamptz);
CREATE TABLE live_buy_core.receipts(session_id uuid,intent_id uuid,command_id uuid,version bigint,kind text,result jsonb);
CREATE TABLE live_buy_core.outbox(session_id uuid,command_id uuid,payload jsonb);
CREATE TABLE live_buy_core.snapshots(session_id uuid,version bigint,id uuid,data jsonb);
CREATE TABLE live_buy_core.fixture_accounts(session_id uuid,cash integer,available integer,snapshot_version integer,positions jsonb);
INSERT INTO live_buy_core.fixture_accounts VALUES ('${a}',200,200,1,'[]'),('${b}',100,100,1,'[]');
CREATE FUNCTION live_buy_core.read_state(sid uuid) RETURNS jsonb LANGUAGE sql AS $$
 SELECT jsonb_build_object('schemaVersion','paper-buy-core-state-v1','sessionId',session_id,'version',snapshot_version::text,
    'snapshotId','${ownerA}','cash',jsonb_build_object('n',cash::text,'d','1'),
    'freeCash',jsonb_build_object('n',available::text,'d','1'),
    'reservedCash',jsonb_build_object('n',(cash-available)::text,'d','1'),
    'cashExpenses',jsonb_build_object('n',(snapshot_version-1)::text,'d','1'),'positions',positions)
 FROM live_buy_core.fixture_accounts WHERE session_id=sid
$$;
CREATE FUNCTION live_buy_core.nonnegative(q jsonb) RETURNS boolean LANGUAGE sql AS $$
 SELECT q->>'n' ~ '^[0-9]+$' AND q->>'d' ~ '^[1-9][0-9]*$'
$$;
CREATE FUNCTION polygon_live_activity.uuid_value(value jsonb) RETURNS boolean LANGUAGE sql AS $$
 SELECT jsonb_typeof(value)='string' AND value#>>'{}' ~ '^[a-f0-9-]{36}$'
$$;
CREATE FUNCTION polygon.version_text(value text) RETURNS boolean LANGUAGE sql AS $$SELECT value ~ '^[1-9][0-9]*$'$$;
CREATE TABLE live_buy_core.fills(session_id uuid,intent_id uuid,net jsonb,notional jsonb,cash_fee jsonb,quantity_fee jsonb);
CREATE TABLE live_buy_core.journal_entries(session_id uuid,intent_id uuid,asset text,account text,amount jsonb);
CREATE TABLE polygon_buy.commands(session_id uuid,command_id uuid,admission_id uuid);
CREATE TABLE polygon_buy.verified_quotes(session_id uuid,settle_id uuid,quote jsonb);
CREATE TABLE polygon_live_activity.observations(session_id uuid,id uuid,sequence bigint,header jsonb,raw_log jsonb,classification text);
CREATE TABLE polygon_live_activity.decisions(session_id uuid,observation_id uuid,sequence bigint,id uuid,execution_id uuid);
CREATE TABLE polygon_live_activity.stream(session_id uuid,high_watermark bigint);
CREATE FUNCTION polygon_buy.item(polygon_live_activity.observations,polygon_live_activity.decisions) RETURNS jsonb
 LANGUAGE sql AS $$SELECT jsonb_build_object(
   'decision',jsonb_build_object('status','filled','copy',jsonb_build_object('executionId',$2.execution_id)),
   'trade',jsonb_build_object('conditionId','0x'||repeat('0',64),'tokenId','42','marketTitle','Archived market','outcome','Yes'))$$;
CREATE FUNCTION live_buy_core.addq(a jsonb,b jsonb) RETURNS jsonb LANGUAGE sql AS $$SELECT jsonb_build_object('n',((a->>'n')::int+(b->>'n')::int)::text,'d','1')$$;
CREATE FUNCTION live_buy_core.negq(a jsonb) RETURNS jsonb LANGUAGE sql AS $$SELECT jsonb_build_object('n',(-(a->>'n')::int)::text,'d','1')$$;
CREATE FUNCTION live_buy_core.subq(a jsonb,b jsonb) RETURNS jsonb LANGUAGE sql AS $$SELECT live_buy_core.addq(a,live_buy_core.negq(b))$$;
CREATE AGGREGATE live_buy_core.sumq(jsonb) (SFUNC=live_buy_core.addq,STYPE=jsonb,INITCOND='{"n":"0","d":"1"}');
CREATE FUNCTION v00_session.utc(t timestamptz) RETURNS text LANGUAGE sql AS $$SELECT to_char(t AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')$$;
`;
const migration=await readFile(installPath,'utf8');
const setup = async () => {
  db=new PGlite();
  await db.exec(schema);
  let install=migration;
const {db_name}= (await db.query('SELECT current_database() AS db_name')).rows[0];
install=install.replaceAll('IN DATABASE shadow_v00','IN DATABASE '+db_name);
install=install.split('\n').filter(line=>!line.startsWith('\\set')&&!line.includes('set_config')).join('\n')
  .replace("SET LOCAL lock_timeout='3s';","SET LOCAL lock_timeout='3s';\nSET LOCAL polygon_pair_activity.expected_system='fixture';");
await db.exec(install);
assert.equal((await db.query('SELECT valid FROM polygon_pair_activity.reader_acl')).rows[0].valid,true);
await db.exec('CREATE ROLE unrelated NOLOGIN');
};
const time = (rank, delta=0) => new Date(Date.UTC(2026,11,8,12,rank,delta)).toISOString();
const nqty = n => '{"n":"'+n+'","d":"1"}';
const addSignal=async (n,windowKind)=>{
  const instant=time(n),expiry=time(n,30), payload='{"kind":"polygon-finalized-buy","header":{},"log":{"side":"BUY","tokenId":"42"}}';
  await db.exec(`
    INSERT INTO demo_delivery.signals VALUES (${n},'key-${n}','${payload}','${instant}','${expiry}','polymarket','wallet');
    INSERT INTO polygon_prefix_replay.fresh_epoch_signals(signal_id,epoch_id,wallet,source_run,height,execution_key,source_payload) VALUES (${n},'${epoch}','wallet','${run}',102,'key-${n}','${payload}');`);
  if(windowKind===null)return;
  await db.exec(`
    INSERT INTO polygon_prefix_replay.dedicated_signal_window VALUES (true,'fixture','${time(n,-1)}','${time(n,45)}');
    INSERT INTO polygon_prefix_replay.dedicated_signal_pin VALUES (true,${n},'key-${n}','${payload}','${instant}','${expiry}');`);
  if(windowKind==='retired'){
    await db.exec(`
      INSERT INTO polygon_prefix_replay.dedicated_closed_pin_receipts
        SELECT p.signal_id,w.cluster_id,'${time(n,46)}',to_jsonb(w),to_jsonb(p),
          jsonb_build_object('wallet','wallet','run_id','${run}','start_block',101,'start_hash','anchor','height',102),
          jsonb_build_object('wallet','wallet','run_id','${release}','height',100)
        FROM polygon_prefix_replay.dedicated_signal_window w CROSS JOIN polygon_prefix_replay.dedicated_signal_pin p;
      DELETE FROM polygon_prefix_replay.dedicated_signal_pin;
      DELETE FROM polygon_prefix_replay.dedicated_signal_window;`);
  }
};
const addExecution=async(n,archived=false)=>{
  const [observation,intent,execution,command,snapshot]=ids(n);
  const oldCash=nqty(100),newCash=nqty(80),notional=nqty(19),fee=nqty(1),zero=nqty(0),posted=nqty(-20);
  const raw='{"side":"BUY","tokenId":"42"}';
  const condition='0x'+'0'.repeat(64),version=n+2;
  await db.exec(`
    INSERT INTO demo_delivery.pair_live_sources VALUES ('${a}',${n},'${observation}','key-${n}','{}','${raw}');
    INSERT INTO demo_delivery.jobs VALUES ('${a}',${n},'${time(n,21)}','acknowledged',NULL,NULL);
    INSERT INTO live_buy_core.intents VALUES ('${a}','${intent}','${observation}',${version},'${condition}','42',${n});
    INSERT INTO live_buy_core.executions VALUES ('${a}','${intent}','${execution}','${command}',${version},'${time(n,20)}');
    INSERT INTO live_buy_core.snapshots VALUES
       ('${a}',${version-1},'${observation}',jsonb_build_object('cash','${oldCash}'::jsonb)),
       ('${a}',${version},'${snapshot}',jsonb_build_object('cash','${newCash}'::jsonb));
    INSERT INTO live_buy_core.receipts
      SELECT '${a}','${intent}','${command}',${version},'settle',
       jsonb_build_object('schemaVersion','paper-buy-core-result-v1','sessionId','${a}','kind','settle',
         'intentId','${intent}','executionId','${execution}','commandId','${command}','version','${version}','state',data)
      FROM live_buy_core.snapshots WHERE version=${version};
    INSERT INTO live_buy_core.outbox SELECT session_id,command_id,result FROM live_buy_core.receipts WHERE command_id='${command}';
    INSERT INTO live_buy_core.fills VALUES ('${a}','${intent}','${nqty(2)}','${notional}','${fee}','${zero}');
    INSERT INTO live_buy_core.journal_entries VALUES ('${a}','${intent}','virtual_USD','paper_cash','${posted}');
    UPDATE live_buy_core.fixture_accounts SET cash=cash-20,available=available-20,snapshot_version=${version},
      positions=jsonb_build_array(jsonb_build_object('conditionId','${condition}','tokenId','42',
        'quantity',jsonb_build_object('n',((200-cash)/10+2)::text,'d','1'),
        'cost',jsonb_build_object('n',(220-cash)::text,'d','1'),'reserved','${zero}'::jsonb))
    WHERE session_id='${a}';`);
  if(archived) await db.exec(`
    INSERT INTO polygon_live_activity.observations VALUES ('${a}','${observation}',${n},'{}','${raw}','accepted');
    INSERT INTO polygon_live_activity.decisions VALUES ('${a}','${observation}',${n},'${intent}','${execution}');
    INSERT INTO polygon_live_activity.stream VALUES ('${a}',${n});`);
};
await setup();
await addSignal(1,'retired');
await addSignal(3,null);
const call=async(owner,sid,readonly=true)=>{
  await db.exec('BEGIN ISOLATION LEVEL SERIALIZABLE'+(readonly?' READ ONLY':''));
  try{
    await db.exec('SET LOCAL SESSION AUTHORIZATION polygon_pair_activity_reader');
    return (await db.query('SELECT polygon_pair_activity.read_confirmed($1,$2) AS reply',[owner,sid])).rows[0].reply;
  }
  finally{await db.exec('ROLLBACK');}
};
const empty=await call(ownerA,a);
assert.equal(empty.schemaVersion,'paper-closed-pair-activity-v2');
assert.deepEqual(empty.recentConfirmed,[]);
assert.deepEqual(empty.account.available,{n:'200',d:'1'});
assert.deepEqual(empty.account.positions,[]);
assert.equal((await call(ownerB,b)).http,200);
assert.deepEqual(await call(ownerA,b),{http:404,reason:'RESOURCE_NOT_FOUND'});
assert.deepEqual(await call(ownerB,a),{http:404,reason:'RESOURCE_NOT_FOUND'});
assert.deepEqual(await call(ownerA,a,false),{http:403,reason:'ACCESS_DENIED'});
const deny = async (role, query) => {
  await db.exec('BEGIN READ ONLY; SET LOCAL SESSION AUTHORIZATION '+role);
  try{await assert.rejects(db.exec(query));}
  finally{await db.exec('ROLLBACK');}
};
await deny('polygon_pair_activity_reader','SELECT * FROM polygon.paper_sessions');
await deny('polygon_pair_activity_reader',"SELECT polygon.recent_confirmed_buys_v1('{}')");
await deny('unrelated',`SELECT polygon_pair_activity.read_confirmed('${ownerA}','${a}')`);
await db.close();
await setup();
await addSignal(5,'retired');
await addExecution(5,true);
await addSignal(7,'active');
await addExecution(7);
const combined=await call(ownerA,a);
assert.deepEqual(combined.recentConfirmed.map(row=>row.executionId),[ids(7)[2],ids(5)[2]]);
assert.deepEqual(combined.account.available,{n:'160',d:'1'});
assert.deepEqual(combined.account.positions.map(row=>row.quantity),[{n:'4',d:'1'}]);
assert.deepEqual(combined.account.positions.map(row=>row.cost),[{n:'40',d:'1'}]);
assert.deepEqual(combined.account.positions.map(row=>[row.marketTitle,row.outcome]),[['Archived market','Yes']]);
assert.equal(combined.schemaVersion,'paper-closed-pair-activity-v2');
const other=await call(ownerB,b);
assert.deepEqual(other.recentConfirmed,[]);
assert.deepEqual(other.account.available,{n:'100',d:'1'});
assert.deepEqual(other.account.positions,[]);
await db.close();
await setup();
await addSignal(7,null);
await addExecution(7);
assert.deepEqual(await call(ownerA,a),{http:503,reason:'RECORD_UNAVAILABLE'});
await db.close();
console.log('PG fixture passed: two owner scopes, ACL-only, no BUY after rearm with a retired 47555-type miss, one durable archived plus one active canonical purchase, orphan execution returns 503.');
