import assert from 'node:assert/strict';
import {execFile} from 'node:child_process';
import {appendFile, mkdtemp, readFile, rm} from 'node:fs/promises';
import {once} from 'node:events';
import {createServer, request as httpRequest} from 'node:http';
import {tmpdir} from 'node:os';
import {join, resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import {promisify} from 'node:util';
import pg from 'pg';

const [bin, settlementSql, apiSource] = process.argv.slice(2);
assert.ok(bin, 'Pass the local PostgreSQL bin directory');
const run = promisify(execFile);
const work = await mkdtemp(join(tmpdir(), 'pm-traded-close-'));
const data = join(work, 'data');
const uuid = n => `10000000-0000-4000-8000-${String(n).padStart(12, '0')}`;
const sid = uuid(1), owner = uuid(2), login = uuid(3), command = uuid(4), stop = uuid(5), slot = uuid(6);
const wrongOwner = uuid(15), wrongLogin = uuid(16), newSession = uuid(19);
const otherSession = uuid(70), otherSlot = uuid(71), sourceId = uuid(72), venueId = uuid(73);
const traderId = uuid(74), revisionId = uuid(75), runId = uuid(9);
const ownerAddress = '0x'+'1'.repeat(40);
const writerRole = suffix => 'polygon_live_writer_'+suffix.repeat(32);
const writerA = writerRole('a'), writerB = writerRole('b');
const fixture = `
CREATE ROLE polygon_owner;
CREATE ROLE polygon_executor;
CREATE ROLE ${writerA} LOGIN;
CREATE ROLE ${writerB} LOGIN;
CREATE SCHEMA polygon AUTHORIZATION polygon_owner;
CREATE SCHEMA polygon_live AUTHORIZATION polygon_owner;
CREATE SCHEMA polygon_live_activity AUTHORIZATION polygon_owner;
CREATE SCHEMA polygon_buy AUTHORIZATION polygon_owner;
CREATE SCHEMA live_buy_core AUTHORIZATION polygon_owner;
CREATE SCHEMA personal_settlement AUTHORIZATION polygon_owner;
CREATE SCHEMA demo_delivery AUTHORIZATION polygon_owner;
CREATE SCHEMA v00_session AUTHORIZATION polygon_owner;
CREATE SCHEMA v00_upstream AUTHORIZATION polygon_owner;
CREATE SCHEMA polygon_close AUTHORIZATION polygon_owner;
GRANT USAGE ON SCHEMA polygon TO polygon_executor;
SET ROLE polygon_owner;
CREATE TABLE polygon.users (id uuid PRIMARY KEY,auth_actor_id uuid);
CREATE TABLE polygon.catalog_sources(id uuid PRIMARY KEY,data_origin text);
CREATE TABLE polygon.traders(id uuid PRIMARY KEY,external_trader_id text NOT NULL);
CREATE TABLE polygon.profile(singleton boolean PRIMARY KEY,enabled boolean NOT NULL);
CREATE TABLE polygon.paper_controls(singleton boolean PRIMARY KEY,enabled boolean NOT NULL);
CREATE TABLE v00_upstream.gate(singleton boolean PRIMARY KEY,is_open boolean NOT NULL,clock_trusted boolean NOT NULL);
CREATE TABLE v00_session.logins (id uuid PRIMARY KEY,actor_id uuid);
CREATE TABLE polygon.setup_reviews(id uuid PRIMARY KEY,slot_observation text,expected_slot_generation bigint);
CREATE TABLE polygon.user_session_slots(id uuid PRIMARY KEY,user_id uuid,current_session_id uuid,generation bigint);
CREATE TABLE polygon.paper_sessions(id uuid PRIMARY KEY,user_id uuid,slot_id uuid,review_id uuid,venue_id uuid,
 source_id uuid,trader_id uuid,trader_revision_id uuid,current_settings_revision_id uuid,iana_timezone text,
 lifecycle text,control_state text,version bigint,current_snapshot_version bigint,current_ledger_sequence bigint,
 started_at timestamptz,created_at timestamptz,updated_at timestamptz,evaluation_deadline_at timestamptz,
 deadline_calculation_version text, UNIQUE(id,slot_id,user_id),
 CONSTRAINT buy_closed_shape CHECK(lifecycle='active' AND evaluation_deadline_at>started_at
   AND (version=1 OR control_state='paper_copying')));
CREATE TABLE polygon.session_snapshots(session_id uuid,id uuid,version bigint,as_of timestamptz,
 free_n numeric,free_d numeric,reserved_n numeric,position_count bigint,position_cost_n numeric,
 data_origin text NOT NULL DEFAULT 'public_api',UNIQUE(session_id,id));
CREATE TABLE polygon.settings_revisions(session_id uuid,id uuid,budget_n numeric,budget_d numeric,
 market_n numeric,market_d numeric,daily_n numeric,daily_d numeric);
CREATE TABLE polygon_live.completions(session_id uuid,id uuid,before_generation bigint,after_generation bigint);
CREATE TABLE polygon_live.results(id uuid,user_id uuid);
CREATE TABLE polygon_live.public_source(database_name name,operator_run_id uuid,source_id uuid,venue_id uuid,trader_id uuid,revision_id uuid);
CREATE TABLE polygon_buy.bindings(session_id uuid,run_id uuid);
CREATE TABLE polygon_buy.admissions(session_id uuid,expires_at timestamptz);
CREATE TABLE polygon_buy.issuer_scopes(session_id uuid,issuer_role name);
CREATE TABLE polygon_buy.ledger_index(session_id uuid,sequence bigint,command_id uuid,settlement_event_id uuid);
CREATE TABLE polygon_buy.snapshot_links(session_id uuid,version bigint,command_id uuid,snapshot_id uuid,settlement_event_id uuid);
CREATE TABLE live_buy_core.scopes(session_id uuid,owner_id uuid,release_id uuid,venue text,timezone_name text,
 budget jsonb,position_limit jsonb,daily_limit jsonb);
CREATE TABLE live_buy_core.heads(session_id uuid,version bigint);
CREATE TABLE live_buy_core.snapshots(session_id uuid,version bigint,id uuid,data jsonb);
CREATE TABLE live_buy_core.positions(session_id uuid,quantity jsonb,reserved jsonb,cost jsonb);
CREATE TABLE live_buy_core.intents(session_id uuid,id uuid);
CREATE TABLE live_buy_core.executions(session_id uuid,intent_id uuid);
CREATE TABLE live_buy_core.receipts(session_id uuid,command_id uuid,version bigint);
CREATE TABLE personal_settlement.payouts(session_id uuid,event_id uuid,version bigint);
CREATE TABLE personal_settlement.issuer_scopes(session_id uuid,issuer_role name);
CREATE TABLE demo_delivery.jobs(session_id uuid,finished_at timestamptz);
CREATE TABLE polygon_close.active_sells(session_id uuid);
CREATE TABLE polygon_live_activity.assignments(session_id uuid PRIMARY KEY,writer_role name,writer_oid oid,run_id uuid,
 database_name name,user_id uuid,source_id uuid,venue_id uuid,trader_id uuid,revision_id uuid,owner_address text);
CREATE TABLE polygon_live_activity.installation(run_id uuid,database_name name);
CREATE TABLE polygon_live_activity.observations(session_id uuid,id uuid,projection text,operation_id uuid,classification text);
CREATE TABLE polygon_live_activity.decisions(session_id uuid,observation_id uuid,status text);
CREATE TABLE polygon_live_activity.conflicts(session_id uuid,operation_id uuid);
CREATE TABLE polygon_live_activity.bound_requests(session_id uuid,operation_id uuid,request jsonb,created_at timestamptz);
CREATE TABLE polygon_live_activity.evaluations(session_id uuid,operation_id uuid);
CREATE TABLE polygon_live_activity.release_record(singleton boolean,run_id uuid,database_name name,database_oid oid);
CREATE FUNCTION polygon.err(code text,status integer DEFAULT 503) RETURNS jsonb
 LANGUAGE sql IMMUTABLE AS $$ SELECT jsonb_build_object('http',status,'reason',code) $$;
CREATE FUNCTION polygon.uuid_text(value text) RETURNS boolean
 LANGUAGE sql IMMUTABLE AS $$ SELECT pg_input_is_valid(value,'uuid') $$;
CREATE FUNCTION polygon.version_text(value text) RETURNS boolean
 LANGUAGE sql IMMUTABLE AS $$ SELECT value~'^[1-9][0-9]*$' AND pg_input_is_valid(value,'bigint') $$;
CREATE FUNCTION polygon.exact_keys(value jsonb,names text[]) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT ARRAY(SELECT jsonb_object_keys(value) ORDER BY 1)=ARRAY(SELECT unnest(names) ORDER BY 1)
$$;
CREATE FUNCTION polygon.guard(auth jsonb) RETURNS jsonb LANGUAGE sql STABLE AS $$
 SELECT coalesce((SELECT jsonb_build_object('http',200,'user_id',u.id,'login_id',l.id)
 FROM polygon.users u JOIN v00_session.logins l ON l.actor_id=u.auth_actor_id
 WHERE l.id::text=auth->>'login_id'),polygon.err('AUTH_REQUIRED',401))
$$;
CREATE FUNCTION polygon.immutable_row() RETURNS trigger LANGUAGE plpgsql AS $$
 BEGIN RAISE EXCEPTION 'immutable fixture history' USING ERRCODE='23514'; END
$$;
CREATE FUNCTION live_buy_core.q(n numeric,d numeric) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
 SELECT jsonb_build_object('n',n::text,'d',d::text)
$$;
CREATE FUNCTION live_buy_core.cmp(a jsonb,b jsonb) RETURNS integer LANGUAGE sql IMMUTABLE AS $$
 SELECT sign((a->>'n')::numeric*(b->>'d')::numeric-(b->>'n')::numeric*(a->>'d')::numeric)::integer
$$;
CREATE FUNCTION live_buy_core.valid(uuid) RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT true $$;
CREATE FUNCTION live_buy_core.event_time(sid uuid,v bigint) RETURNS timestamptz LANGUAGE sql STABLE AS $$
 SELECT as_of FROM polygon.session_snapshots WHERE session_id=sid AND version=v
$$;
CREATE FUNCTION polygon_buy.expected_snapshot(sid uuid,v bigint) RETURNS polygon.session_snapshots
 LANGUAGE sql STABLE AS $$ SELECT * FROM polygon.session_snapshots WHERE session_id=sid AND version=v $$;
CREATE FUNCTION polygon_buy.database_oid() RETURNS oid LANGUAGE sql STABLE AS $$
 SELECT oid FROM pg_database WHERE datname=current_database()
$$;
CREATE FUNCTION polygon_buy.item(o polygon_live_activity.observations,d polygon_live_activity.decisions)
 RETURNS jsonb LANGUAGE sql STABLE AS $$ SELECT jsonb_build_object('decision',jsonb_build_object('status',o.projection)) $$;
CREATE FUNCTION polygon_live.initial_valid(uuid) RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT true $$;
CREATE FUNCTION polygon_live.source_admitted(uuid,uuid,uuid,uuid,uuid) RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT true $$;
CREATE FUNCTION polygon_live.result_valid(uuid) RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT true $$;
CREATE FUNCTION polygon_live.terminal_valid(uuid) RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT false $$;
CREATE FUNCTION personal_settlement.valid(uuid) RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT true $$;
CREATE FUNCTION v00_session.utc(timestamptz) RETURNS text LANGUAGE sql STABLE AS $$
 SELECT to_char($1 AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"') $$;
RESET ROLE;`;

const repo = new URL('../../../', import.meta.url);
const read = path => readFile(new URL(path, repo), 'utf8');
const old = await read('tools/oracle-collectors/install/postgres/010-writer.sql');
const integrity = await read('tools/staff-q06-local/kit/polygon-live-db-20261113/sql/005-integrity.sql');
const kit = 'tools/staff-q06-local/kit/polygon-live-db-20261113/';
const [publicSource, installation, shapes, storage, guard, runtime, state, bound, wrappers] = await Promise.all([
    'sql/004-public-source.sql','activity-db/002-installation.sql','activity-db/002-shapes.sql','activity-db/003-storage-derived.sql',
    'activity-db/005-guard.sql','activity-db/006-runtime-derived.sql','activity-db/008-integrity-derived.sql',
    'activity-db/010-bound-integrity-derived.sql','activity-db/012-wrappers.sql'
].map(file=>read(kit+file)));
const projection = settlementSql
    ? await readFile(settlementSql, 'utf8')
    : await read('local-data/polymarket-personal-settlement-20261121/oracle-transfer/db/002-projection.sql');
function definition(source, name) {
    const start = source.search(new RegExp(`CREATE (?:OR REPLACE )?FUNCTION ${name}\\(`));
    const end = source.indexOf('$$;', start);
    assert.ok(start >= 0 && end > start, name);
    return source.slice(start, end + '$$;'.length);
}
const logs = [];
let db, running = false;
let api, apiPool;
const tool = (name, args) => run(join(bin, name), args);
const scalar = async (sql, params) => Object.values((await db.query(sql, params)).rows[0])[0];
const approve = (stopId=stop) => scalar('SELECT polygon_live.approve_traded_completion($1,3,1,$2,$3)',[sid,stopId,'a'.repeat(64)]);
async function transaction(fn) {
    await db.query('BEGIN ISOLATION LEVEL SERIALIZABLE');
    try {const value=await fn(); await db.query('COMMIT'); return value;}
    catch(error) {await db.query('ROLLBACK'); throw error;}
}
const request = (clearance, loginId=login) => ({auth:{login_id:loginId},session_id:sid,
    client_command_id:command,clearance_id:clearance,expected_session_version:'3',expected_slot_generation:'1'});
const completeInTransaction = async body => {
    await db.query('SET LOCAL ROLE polygon_executor');
    return scalar('SELECT polygon.complete_traded_demo_v1($1)',[body]);
};
const complete = body => transaction(()=>completeInTransaction(body));
const financeState = () => scalar(`SELECT jsonb_build_object(
 'snapshots',(SELECT jsonb_agg(s ORDER BY session_id,version) FROM live_buy_core.snapshots s),
 'public',(SELECT jsonb_agg(s ORDER BY session_id,version) FROM polygon.session_snapshots s),
 'ledger',(SELECT jsonb_agg(j ORDER BY sequence) FROM polygon_buy.ledger_index j),
 'links',(SELECT jsonb_agg(l ORDER BY version) FROM polygon_buy.snapshot_links l),
 'payouts',(SELECT jsonb_agg(p ORDER BY version) FROM personal_settlement.payouts p)
)`);
const activityState = () => scalar(`SELECT jsonb_build_object(
 'stream',(SELECT jsonb_agg(st ORDER BY session_id) FROM polygon_live_activity.stream st),
 'sourceOperations',(SELECT jsonb_agg(o ORDER BY id) FROM polygon_live_activity.operations o),
 'sourceCalls',(SELECT jsonb_agg(c ORDER BY operation_id) FROM polygon_live_activity.calls c)
)`);
async function installStopRuntime() {
    const activityStorage=storage.slice(storage.indexOf('CREATE TABLE polygon_live_activity.operations('),
        storage.indexOf('CREATE TABLE polygon_live_activity.observations('));
    const deferredState=state.slice(state.indexOf('CREATE CONSTRAINT TRIGGER activity_stream_complete '));
    const boundTriggers=bound.slice(bound.indexOf('DO $$ DECLARE n text;'));
    await db.query('SET ROLE polygon_owner;'+[
        shapes,activityStorage,definition(publicSource,'polygon_live.public_valid'),
        definition(installation,'polygon_live_activity.role_valid'),guard,runtime,
        state.slice(0,state.indexOf('CREATE CONSTRAINT TRIGGER activity_stream_complete ')),
        bound.slice(0,bound.indexOf('DO $$ DECLARE n text;')),
        wrappers,deferredState,boundTriggers
    ].join('\n')+`
    CREATE TRIGGER immutable_operation BEFORE UPDATE OR DELETE ON polygon_live_activity.operations
      FOR EACH ROW EXECUTE FUNCTION polygon.immutable_row();
    REVOKE ALL ON ALL FUNCTIONS IN SCHEMA polygon,polygon_live,polygon_live_activity FROM PUBLIC;
    GRANT USAGE ON SCHEMA polygon TO ${writerA},${writerB};
    GRANT EXECUTE ON FUNCTION polygon.live_activity_arm(jsonb),polygon.live_activity_ingest(jsonb),
      polygon.live_activity_stop(jsonb),polygon.live_activity_lookup(jsonb) TO ${writerA},${writerB};
    RESET ROLE;`);
}

async function seedArmedSource(sessionId,userId,writer,arm,block) {
    const header={number:String(block),hash:'0x'+String(block).padStart(64,'0'),parentHash:'0x'+String(block-1).padStart(64,'0'),
        timestampSeconds:'1000'};
    await db.query(`INSERT INTO polygon_live_activity.assignments
      SELECT $1,rolname,oid,$2,current_database(),$3,$4,$5,$6,$7,$8 FROM pg_roles WHERE rolname=$9`,
        [sessionId,runId,userId,sourceId,venueId,traderId,revisionId,ownerAddress,writer]);
    // Both streams have already armed before this expired-session replay. Only
    // these earlier arm receipts are fixture data. The stop must use the RPC.
    const armedAt=new Date(Date.now()-14*86_400_000).toISOString();
    const request={runId,operationId:arm,sessionId,baseline:header,baselineReceivedAt:armedAt,evidenceSha256:'2'.repeat(64)};
    const result={operationId:arm,sessionId,kind:'arm',armedAt,checkpoint:{number:header.number,hash:header.hash}};
    await db.query(`INSERT INTO polygon_live_activity.stream
      (session_id,baseline,armed_at,arm_operation_id,last_operation_id,checkpoint,status)
      VALUES ($1,$2,$3,$4,$4,polygon_live_activity.cp($2),'observing')`,[sessionId,header,armedAt,arm]);
    await db.query("SELECT polygon_live_activity.save_result($1,'arm',$2,$3)",[request,result,armedAt]);
    await db.query(`INSERT INTO polygon_live_activity.calls
      VALUES($1,$2,'arm',$3,polygon_live_activity.digest('arm'||chr(10)||$3::jsonb::text),$4)`,
        [sessionId,arm,{session_id:sessionId,request},armedAt]);
}

async function issueStop(writer, body) {
    const scoped=new pg.Client({host:work,database:'shadow_v00',user:writer});
    await scoped.connect();
    try {
        await scoped.query('BEGIN ISOLATION LEVEL SERIALIZABLE');
        const reply=await scoped.query('SELECT polygon.live_activity_stop($1) AS reply',[body]);
        await scoped.query('COMMIT');
        return reply.rows[0].reply;
    } finally {await scoped.end();}
}
async function startPersonalApi() {
    const loadApi = file => import(pathToFileURL(resolve(apiSource,file)).href);
    const [{PaperService},{paperHandler},{REVIEW_PROFILE}] = await Promise.all([
        loadApi('paper/service.ts'),loadApi('http/handler.ts'),loadApi('real-demo/review-profile.mjs')
    ]);
    const amount = n => ({n:String(n),d:'1'});
    const now = new Date();
    const daysAgo = days => new Date(+now-days*86_400_000).toISOString();
    const day = now.toISOString().slice(0,10);
    const nextResetAt = new Date(Date.parse(day+'T00:00:00.000Z')+86_400_000).toISOString();
    const {catalogSourceId,traderId,traderRevisionId} = REVIEW_PROFILE;
    const tuples = [[sid,uuid(33),'3',true,202],[newSession,uuid(34),'1',false,200]];
    const wire = tuples.map(([sessionId,snapshotId,version,traded,cash])=>{
        const asOf = traded ? daysAgo(1) : now.toISOString();
        const startedAt = traded ? daysAgo(16) : asOf;
        const summary = {sessionId,venueId:uuid(65),catalogSourceId,traderId,traderRevisionId,
            settingsRevisionId:uuid(8),mode:'paper',traderDisplayName:'Fixture trader',dataOrigin:'public_api',
            lifecycle:'active',controlState:traded?'paper_copying':'copying_not_connected',
            contentState:traded?'HAS_ACTIVITY':'EMPTY',coverageState:traded?'trade_data_unvalued':'no_trade_data',
            sessionVersion:version,snapshotVersion:version,asOf,startedAt,evaluationDeadlineAt:traded?daysAgo(2):
                new Date(+now+14*86_400_000).toISOString(),createdAt:startedAt,updatedAt:asOf,
            ianaTimezone:'UTC',deadlineCalculationVersion:'paper-evaluation-deadline-v1',timezoneDatabaseVersion:'fixture'};
        const settings = {settingsRevisionId:uuid(8),sessionId,policyVersionId:uuid(61),commandReceiptId:uuid(62),
            recordSchemaVersion:'v1',sequence:'1',previousRevisionId:null,sizingMode:'fixed',budget:amount(200),
            fixedAmount:amount(10),copyPercent:null,marketLimitPercent:'50.00',dailyBuyLimitPercent:'25.00',
            effectiveMarketLimit:amount(100),effectiveDailyBuyLimit:amount(50),calculationVersion:'paper-settings-calculation-v1',
            signalMaxAgeSeconds:30,createdAt:startedAt};
        const quantities = {free:amount(cash),reserved:amount(0),positionCost:amount(0),positionValue:amount(0)};
        const financialSnapshot = {snapshotId,sessionId,settingsRevisionId:uuid(8),recordSchemaVersion:'v1',
            snapshotVersion:version,sessionVersion:version,ledgerSequence:version,projectionCalculationVersion:'paper-empty-snapshot-v1',
            lifecycle:'active',controlState:summary.controlState,contentState:summary.contentState,dataOrigin:summary.dataOrigin,
            coverageState:summary.coverageState,unit:'virtual_USD',initialFunding:amount(200),...quantities,
            equity:amount(cash),tradingResult:amount(0),tradeCount:'0',positionCount:'0',orderCount:'0',asOf,createdAt:asOf};
        const financial = {schemaVersion:'paper-buy-core-state-v3',sessionId,version,snapshotId,cash:amount(cash),
            reservedCash:amount(0),freeCash:amount(cash),cashExpenses:amount(0),positions:[],daily:[],
            settlementTotals:{payout:amount(12),costReleased:amount(10)},
            saleTotals:{grossProceeds:amount(0),costReleased:amount(0),sellFees:amount(0)}};
        return {legacy:{summary,settings,financialSnapshot},buy:{schemaVersion:'live-buy-session-v3',
            sessionId,sessionVersion:version,snapshotId,snapshotVersion:version,ledgerSequence:version,asOf,ianaTimezone:'UTC',
            financial,valuation:{status:'unavailable'},context:{summary,settings},positionLabels:[],
            dailyContext:{day,timezone:'UTC',used:amount(0),reserved:amount(0),limit:amount(50),nextResetAt,asOf:now.toISOString()}}};
    });
    await db.query('SET ROLE polygon_owner;'+`
        CREATE TABLE polygon.fixture_session_wire(id uuid PRIMARY KEY, payload jsonb);
        CREATE FUNCTION polygon_buy.body(sid uuid) RETURNS jsonb LANGUAGE sql STABLE AS $$
         SELECT jsonb_set(w.payload->'buy','{context,summary,lifecycle}',to_jsonb(p.lifecycle))
         FROM polygon.fixture_session_wire w JOIN polygon.paper_sessions p ON p.id=w.id WHERE w.id=sid $$;
        CREATE FUNCTION polygon.q04_session(p jsonb) RETURNS jsonb LANGUAGE sql SECURITY DEFINER AS $$
         SELECT jsonb_build_object('http',200,'session',w.payload->'legacy')
         FROM polygon.fixture_session_wire w WHERE w.id::text=p->>'session_id' $$;
        GRANT EXECUTE ON FUNCTION polygon.q04_session(jsonb) TO polygon_executor;
        ${definition(old,'polygon.buy_session_read_v1')}
        GRANT EXECUTE ON FUNCTION polygon.buy_session_read_v1(jsonb) TO polygon_executor;
        RESET ROLE;`);
    for (const [id,payload] of [[sid,wire[0]],[newSession,wire[1]]])
        await db.query('INSERT INTO polygon.fixture_session_wire VALUES ($1,$2)',[id,payload]);
    apiPool = new pg.Pool({host:work,database:'shadow_v00',user:'postgres',options:'-c role=polygon_executor'});
    const origin='https://completion.fixture';
    const path=join(work,'api.sock');
    api=createServer(paperHandler({origin,service:new PaperService({pool:apiPool,cursor:null,calendar:null,startEnabled:false}),
        readCredentialKey:()=>Buffer.alloc(32)}));
    api.listen(path);
    await once(api,'listening');
    return (method,route,loginId,body)=>new Promise((resolve,reject)=>{
        const headers={host:'completion.fixture','x-shadow-login-id':loginId,
            cookie:`__Host-shadow-user-login-${loginId}=${Buffer.alloc(32).toString('base64url')}`};
        if(method==='POST')Object.assign(headers,{origin,'x-shadow-auth-request':'1','content-type':'application/json'});
        const req=httpRequest({socketPath:path,path:route,method,headers},res=>{
            const chunks=[];
            res.on('data',chunk=>chunks.push(chunk));
            res.on('end',()=>resolve({status:res.statusCode,body:JSON.parse(Buffer.concat(chunks).toString())}));
            res.on('error',reject);
        });
        req.on('error',reject);
        req.end(body===undefined?undefined:JSON.stringify(body));
    });
}
try {
    await tool('initdb',['-D',data,'-U','postgres','-A','trust','--locale=C','--encoding=UTF8']);
    await appendFile(join(data,'postgresql.conf'),`
listen_addresses = ''
cluster_name = 'cct_polymarket_completion_replay'
unix_socket_directories = '${work}'
unix_socket_permissions = 0700
`);
    await tool('pg_ctl',['start','-D',data,'-l',join(work,'postgres.log'),'-w']);
    running=true;
    db=new pg.Client({host:work,database:'postgres',user:'postgres'}); await db.connect();
    await db.query('CREATE DATABASE shadow_v00');
    await db.end();
    db=new pg.Client({host:work,database:'shadow_v00',user:'postgres'}); await db.connect();
    await db.query(fixture);
    const payoutOverlay = projection.slice(projection.indexOf('DO $$\nDECLARE\n    d text :='),projection.indexOf('CREATE FUNCTION personal_settlement.enforce()'));
    await db.query('SET ROLE polygon_owner;'+[
        definition(integrity,'polygon_live.slot_valid'),definition(integrity,'polygon_live.enforce'),
        definition(old,'polygon_live.session_write_guard'),definition(old,'polygon_buy.session_valid'),
        definition(old,'polygon.session_valid'),payoutOverlay
    ].join('\n')+`
    CREATE TRIGGER live_session_write BEFORE INSERT OR UPDATE OR DELETE ON polygon.paper_sessions
      FOR EACH ROW EXECUTE FUNCTION polygon_live.session_write_guard();
    CREATE CONSTRAINT TRIGGER complete_lifecycle AFTER INSERT OR UPDATE ON polygon.user_session_slots
      DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION polygon_live.enforce();
    RESET ROLE;`);
    await installStopRuntime();
    // The test fixture represents a version-3 head after a recorded BUY and payout.
    // Load retained history before installing the writer triggers on its final row.
    await db.query(`ALTER TABLE polygon.paper_sessions DISABLE TRIGGER live_session_write;
      ALTER TABLE polygon.user_session_slots DISABLE TRIGGER complete_lifecycle;
      INSERT INTO polygon.users VALUES ('${owner}','${uuid(21)}'),('${wrongOwner}','${uuid(22)}');
      INSERT INTO v00_session.logins VALUES ('${login}','${uuid(21)}'),('${wrongLogin}','${uuid(22)}');
      INSERT INTO polygon.setup_reviews VALUES ('${uuid(7)}','absent',NULL),('${uuid(77)}','absent',NULL);
      INSERT INTO polygon.catalog_sources VALUES ('${sourceId}','public_api');
      INSERT INTO polygon.traders VALUES ('${traderId}','${ownerAddress}');
      INSERT INTO polygon.profile VALUES (true,true);
      INSERT INTO polygon.paper_controls VALUES (true,true);
      INSERT INTO v00_upstream.gate VALUES (true,true,true);
      INSERT INTO polygon_live.public_source VALUES
        (current_database(),'${runId}','${sourceId}','${venueId}','${traderId}','${revisionId}');
      INSERT INTO polygon_live_activity.installation VALUES ('${runId}',current_database());
      INSERT INTO polygon.user_session_slots VALUES ('${slot}','${owner}','${sid}',1),('${otherSlot}','${wrongOwner}','${otherSession}',1);
      INSERT INTO polygon.paper_sessions VALUES
       ('${sid}','${owner}','${slot}','${uuid(7)}','${venueId}','${sourceId}','${traderId}','${revisionId}',
        '${uuid(8)}','UTC','active','paper_copying',3,3,3,now()-interval '16 days',now()-interval '16 days',
        now()-interval '1 day',now()-interval '2 days','paper-evaluation-deadline-v1'),
       ('${otherSession}','${wrongOwner}','${otherSlot}','${uuid(77)}','${venueId}','${sourceId}','${traderId}','${revisionId}',
        '${uuid(78)}','UTC','active','copying_not_connected',1,1,1,now()-interval '16 days',now()-interval '16 days',
        now()-interval '16 days',now()+interval '2 days','paper-evaluation-deadline-v1');
      INSERT INTO polygon.settings_revisions VALUES ('${sid}','${uuid(8)}',200,1,100,1,50,1);
      INSERT INTO polygon_buy.bindings VALUES ('${sid}','${uuid(9)}');
      INSERT INTO polygon_live_activity.release_record VALUES (true,'${uuid(9)}',current_database(),polygon_buy.database_oid());
      INSERT INTO live_buy_core.scopes VALUES ('${sid}','${owner}','${uuid(9)}','polymarket','UTC',
        live_buy_core.q(200,1),live_buy_core.q(100,1),live_buy_core.q(50,1));
      INSERT INTO live_buy_core.heads VALUES ('${sid}',3);
      INSERT INTO live_buy_core.intents VALUES ('${sid}','${uuid(10)}');
      INSERT INTO live_buy_core.executions VALUES ('${sid}','${uuid(10)}');
      INSERT INTO live_buy_core.receipts VALUES ('${sid}','${uuid(11)}',2);
      INSERT INTO personal_settlement.payouts VALUES ('${sid}','${uuid(12)}',3);
      INSERT INTO polygon.session_snapshots VALUES
        ('${sid}','${uuid(31)}',1,now()-interval '16 days',200,1,0,0,0),
        ('${sid}','${uuid(32)}',2,now()-interval '3 days',190,1,0,1,10),
        ('${sid}','${uuid(33)}',3,(SELECT updated_at FROM polygon.paper_sessions WHERE id='${sid}'),202,1,0,0,0),
        ('${otherSession}','${uuid(79)}',1,now()-interval '16 days',200,1,0,0,0);
      INSERT INTO live_buy_core.snapshots
      SELECT session_id,version,id,jsonb_build_object('freeCash',live_buy_core.q(free_n,free_d),
       'reservedCash',live_buy_core.q(0,1),'positions','[]'::jsonb) FROM polygon.session_snapshots WHERE session_id='${sid}';
      INSERT INTO polygon_buy.snapshot_links VALUES
       ('${sid}',2,'${uuid(11)}','${uuid(32)}',NULL),('${sid}',3,NULL,'${uuid(33)}','${uuid(12)}');
      INSERT INTO polygon_buy.ledger_index VALUES
       ('${sid}',1,NULL,NULL),('${sid}',2,'${uuid(11)}',NULL),('${sid}',3,NULL,'${uuid(12)}');
      ALTER TABLE polygon.paper_sessions ENABLE TRIGGER live_session_write;
      ALTER TABLE polygon.user_session_slots ENABLE TRIGGER complete_lifecycle;`);
    await transaction(async()=>{
        await seedArmedSource(sid,owner,writerA,uuid(80),100);
        await seedArmedSource(otherSession,wrongOwner,writerB,uuid(81),101);
    });
    assert.equal(await scalar('SELECT polygon.session_valid($1)',[sid]),true);
    await db.query(await read('tools/oracle-collectors/recovery/polymarket-traded-completion.sql'));
    await assert.rejects(()=>transaction(approve),{code:'55000'});
    const beforeStopFinance=await financeState();
    const beforeStopActivity=await activityState();
    const stopRequest={runId,operationId:stop,sessionId:sid,status:'stopped',evidenceSha256:'c'.repeat(64)};
    const stopBody={session_id:sid,request:stopRequest};
    assert.deepEqual(await issueStop(writerB,stopBody),{http:403,reason:'ACCESS_DENIED'});
    assert.deepEqual(await activityState(),beforeStopActivity);
    const stopResult=await issueStop(writerA,stopBody);
    assert.deepEqual(stopResult,{http:200,result:{operationId:stop,kind:'stop',sessionId:sid,status:'stopped'}});
    assert.deepEqual(await issueStop(writerA,stopBody),stopResult);
    assert.deepEqual(await issueStop(writerA,{...stopBody,request:{...stopRequest,evidenceSha256:'d'.repeat(64)}}),
        {http:409,reason:'KEY_REUSE_CONFLICT'});
    const afterStopActivity=await activityState();
    assert.equal(afterStopActivity.sourceOperations.length,beforeStopActivity.sourceOperations.length+1);
    assert.equal(afterStopActivity.sourceCalls.length,beforeStopActivity.sourceCalls.length+1);
    assert.equal(afterStopActivity.sourceOperations.filter(operation=>operation.id===stop).length,1);
    assert.equal(afterStopActivity.sourceCalls.filter(call=>call.operation_id===stop).length,1);
    for (const stream of beforeStopActivity.stream) {
        const after=afterStopActivity.stream.find(candidate=>candidate.session_id===stream.session_id);
        assert.deepEqual(after,stream.session_id===sid ? {...stream,status:'stopped',last_operation_id:stop} : stream);
    }
    assert.deepEqual(await financeState(),beforeStopFinance);
    assert.equal(await scalar('SELECT polygon_live_activity.calls_valid($1)',[sid]),true);
    await assert.rejects(()=>transaction(()=>approve(uuid(80))),{code:'55000'});
    const clearance=await transaction(approve);
    assert.equal((await complete(request(clearance,wrongLogin))).http,404);
    assert.deepEqual(await complete(request(uuid(52))),{http:409,reason:'SESSION_NOT_SETTLED'});
    await assert.rejects(() => scalar('SELECT polygon.complete_traded_demo_v1($1)',[request(clearance)]),{code:'25001'});
    const before=await financeState();
    const invalidStates=[
        `INSERT INTO demo_delivery.jobs VALUES ('${sid}',NULL)`,
        `INSERT INTO live_buy_core.intents VALUES ('${sid}','${uuid(14)}')`,
        `INSERT INTO live_buy_core.positions VALUES ('${sid}',live_buy_core.q(1,1),live_buy_core.q(0,1),live_buy_core.q(1,1))`,
        `INSERT INTO polygon_buy.admissions VALUES ('${sid}',now()+interval '1 minute')`,
        `INSERT INTO polygon_close.active_sells VALUES ('${sid}')`,
        `INSERT INTO polygon_live_activity.observations(session_id,id,projection) VALUES ('${sid}','${uuid(51)}','pending');
           INSERT INTO polygon_live_activity.decisions VALUES ('${sid}','${uuid(51)}','pending')`
    ];
    for (const add of invalidStates) {
        await db.query('BEGIN ISOLATION LEVEL SERIALIZABLE');
        try {
            await db.query(add);
            assert.deepEqual(await completeInTransaction(request(clearance)),{http:409,reason:'SESSION_NOT_SETTLED'});
        } finally {await db.query('ROLLBACK');}
    }
    assert.deepEqual(await financeState(),before);
    assert.deepEqual(await activityState(),afterStopActivity);
    const http = apiSource ? await startPersonalApi() : null;
    const completePath=`/api/sessions/${sid}/complete-traded`;
    const readPath=`/api/sessions/${sid}?requestSchemaVersion=v1`;
    const replayBody={requestSchemaVersion:'v1',clientCommandId:command,clearanceId:clearance,
        expectedSessionVersion:'3',expectedSlotGeneration:'1'};
    let activeRead, httpCompletion;
    if(http){
        activeRead=await http('GET',readPath,login);
        assert.equal(activeRead.status,200,JSON.stringify(activeRead.body));
        assert.equal(activeRead.body.session.context.summary.lifecycle,'active');
        assert.equal((await http('POST',completePath,wrongLogin,replayBody)).status,404);
        assert.equal((await http('POST',completePath,login,{...replayBody,clearanceId:uuid(53)})).body.reasonCode,'SESSION_NOT_SETTLED');
        httpCompletion=await http('POST',completePath,login,replayBody);
        assert.equal(httpCompletion.status,200,JSON.stringify(httpCompletion.body));
    }
    const result=await complete(request(clearance));
    assert.equal(result.http,200);
    assert.equal(result.snapshotId,uuid(33));
    assert.equal(result.snapshotVersion,'3');
    assert.equal(result.releasedSlotGeneration,'2');
    assert.deepEqual(await complete(request(clearance)),result);
    assert.deepEqual(await complete({...request(clearance),expected_session_version:'2'}),{http:409,reason:'KEY_REUSE_CONFLICT'});
    assert.deepEqual(await complete({...request(clearance),client_command_id:uuid(20)}),{http:409,reason:'VERSION_CONFLICT'});
    assert.equal(await scalar('SELECT count(*)::int FROM polygon_live.traded_completions'),1);
    assert.equal(await scalar('SELECT polygon.session_valid($1)',[sid]),true);
    assert.equal(await scalar("SELECT lifecycle='completed' AND version=3 FROM polygon.paper_sessions WHERE id=$1",[sid]),true);
    assert.equal(await scalar('SELECT current_session_id IS NULL AND generation=2 FROM polygon.user_session_slots WHERE id=$1',[slot]),true);
    await assert.rejects(() => db.query("UPDATE polygon.paper_sessions SET lifecycle='active' WHERE id=$1",[sid]),{code:'23514'});
    await assert.rejects(() => db.query('DELETE FROM polygon_live.traded_completions WHERE session_id=$1',[sid]),{code:'23514'});
    assert.deepEqual(await financeState(),before);
    assert.deepEqual(await activityState(),afterStopActivity);
    await transaction(async () => {
        await db.query(`INSERT INTO polygon.setup_reviews VALUES ('${uuid(18)}','present',2);
          INSERT INTO polygon.catalog_sources VALUES ('${uuid(41)}','public_api');
          INSERT INTO polygon.paper_sessions VALUES ('${newSession}','${owner}','${slot}','${uuid(18)}',NULL,'${uuid(41)}',NULL,NULL,
            '${uuid(8)}','UTC','active','copying_not_connected',1,1,1,now(),now(),now(),now()+interval '14 days',
            'paper-evaluation-deadline-v1');
          INSERT INTO polygon.session_snapshots VALUES ('${newSession}','${uuid(34)}',1,now(),200,1,0,0,0);
          UPDATE polygon.user_session_slots SET current_session_id='${newSession}',generation=3 WHERE id='${slot}';`);
    });
    assert.equal(await scalar('SELECT polygon.session_valid($1)',[sid]),true);
    assert.deepEqual(await complete(request(clearance)),result);
    if(http){
        const currentPath='/api/sessions/current?requestSchemaVersion=v1';
        const currentBefore=await http('GET',currentPath,login);
        assert.equal(currentBefore.status,200,JSON.stringify(currentBefore.body));
        assert.equal(currentBefore.body.session.summary.sessionId,newSession);
        const historical=await http('GET',readPath,login);
        assert.equal(historical.status,200,JSON.stringify(historical.body));
        assert.equal(historical.body.session.context.summary.lifecycle,'completed');
        assert.equal(historical.body.session.snapshotId,uuid(33));
        assert.deepEqual(historical.body.session.financial,activeRead.body.session.financial);
        assert.equal((await http('GET',readPath,wrongLogin)).status,404);
        assert.deepEqual(await http('POST',completePath,login,replayBody),httpCompletion);
        assert.deepEqual(await http('GET',currentPath,login),currentBefore);
        logs.push('personal HTTP retained old snapshot and kept new current session');
    }
    logs.push('stock scoped stop recorded once and only its stream changed','eight unsafe states refused',
        'foreign owner refused','identical replay and immutable finance','next slot generation preserved');
    console.log(JSON.stringify({passed:logs}));
} finally {
    if (api) await new Promise(resolve=>api.close(resolve));
    if (apiPool) await apiPool.end();
    if (db) await db.end().catch(()=>{});
    if (running) await tool('pg_ctl',['stop','-D',data,'-m','fast','-w']);
    await rm(work,{recursive:true,force:true});
}
