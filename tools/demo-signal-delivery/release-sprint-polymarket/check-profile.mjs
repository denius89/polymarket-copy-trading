import assert from 'node:assert/strict';
import {randomBytes,randomUUID} from 'node:crypto';
import {readFile,mkdtemp,rm} from 'node:fs/promises';
import {join,resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
const [pglite,catalogBaseline,activationBaseline]=process.argv.slice(2);
assert.ok(pglite&&catalogBaseline&&activationBaseline,'Pass PGlite dist, catalog body.sql and colleague activation.sql');
const {PGlite}=await import(pathToFileURL(join(pglite,'index.js')));
const {pgcrypto}=await import(pathToFileURL(join(pglite,'contrib/pgcrypto.js')));
const kit=resolve('local-data/polymarket-active-demo-20261122/isolated-replay/kit/polygon-live-buy-compose-20261113');
const {baseline}=await import(pathToFileURL(join(kit,'fixture/baseline.mjs')));
const candidate=new URL('./',import.meta.url);
const cast=value=>"'"+String(value).replaceAll("'","''")+"'";
const sql=(s,v={})=>s.replace(/(?:\\set[^\n]*\n)/g,'').replace(/:'([a-z0-9_]+)'/g,(_,name)=>cast(v[name]));
let connection, stage='startup';
const dataDir=await mkdtemp('/private/tmp/cct-profile-pg-');
try {
  const boot=new PGlite({dataDir});
  try {await boot.exec('CREATE DATABASE shadow_v00');} finally {await boot.close();}
  connection=new PGlite({database:'shadow_v00',dataDir,extensions:{pgcrypto}});
  const db={exec:s=>connection.exec(s),query:(s,v)=>connection.query(s,v)};
  await db.exec('CREATE EXTENSION pgcrypto');
  const one=async(s,v=[]) => (await db.query(s,v)).rows[0];
  const rpc=async (name,payload)=>(await one('SELECT polygon.'+name+'($1::jsonb) result',[payload])).result;
  const tx=async(role,work)=>{
    await db.exec('BEGIN ISOLATION LEVEL SERIALIZABLE');
    try{
      if(role)await db.exec('SET LOCAL SESSION AUTHORIZATION '+role);
      const result=await work();await db.exec('COMMIT');return result;
    } catch(e){await db.exec('ROLLBACK');throw e;}
    finally{if(role)await db.exec('SET SESSION AUTHORIZATION postgres');}
  };
  process.env.USER_KEY=randomBytes(32).toString('hex');
  process.env.FIXTURE_TZ=process.versions.tz;
  stage='base fixture';
  const users=await baseline(db);
  await tx(null,async()=>{
    await db.query("SELECT set_config('shadow.clean_catalog_owner',$1,true)",[users[0].uid]);
    await db.exec(await readFile(catalogBaseline,'utf8'));
  });
  await db.query("INSERT INTO polygon_live.admissions SELECT $1,source_id FROM polygon_live.admissions WHERE user_id=$2",[users[1].uid,users[0].uid]);

  await db.query("INSERT INTO polygon.scope_sources SELECT scope.id,a.source_id FROM polygon.read_scopes scope JOIN polygon_live.admissions a ON a.user_id=scope.user_id WHERE a.user_id=$1",[users[1].uid]);
  stage='exact colleague preimage install';
  let preimage=(await readFile(activationBaseline,'utf8')).split('CREATE FUNCTION demo_delivery.enqueue_colleague_polymarket()')[0]+'COMMIT;';
  const pins=await one("SELECT (pg_control_system()).system_identifier::text cluster_id,oid::text database_oid FROM pg_database WHERE datname=current_database()");
  await db.exec(sql(preimage,{...pins,system_identifier:pins.cluster_id}));
  const release=await one("SELECT run_id::text,manifest_sha256 FROM polygon_live_activity.release_record WHERE singleton");
  const wallet='0x0d6a1ada6d7ff785ab4b7263d9ce8e2baa85aa98';
  const start=async (user)=>tx('polygon_executor',async()=>{
    const match=await rpc('real_trader_resolve',{auth:user.auth,venue_code:'polymarket',external_trader_id:wallet});
    assert.equal(match.http,200);
    const t=match.lookup.matches[0].trader;
    const draft=await rpc('c04_save',{auth:user.auth,draft_id:null,raw_encoding:'utf8-base64-v1',
      request:{requestSchemaVersion:'v1',clientCommandId:randomUUID(),locale:'ru',step:'configure',
      entryContext:'catalog',venueId:t.venueId,traderId:t.traderId,selectedMode:'fixed',rawBudget:'MjAw',rawFixedAmount:'MTA=',rawCopyPercent:null,rawMarketLimitPercent:'MjA=',rawDailyBuyLimitPercent:'MTU=',proposedTimezone:'Europe/Warsaw'}});
    assert.equal(draft.http,201);
    const review=await rpc('c05_validate',{auth:user.auth,request:{requestSchemaVersion:'v1',draftId:draft.receipt.result.draftId,expectedDraftVersion:'1',proposedTimezone:'Europe/Warsaw'}});
    assert.equal(review.review.allowedToStart,true);
    const plan=await rpc('c06_prepare',{auth:user.auth,request:{requestSchemaVersion:'v1',clientCommandId:randomUUID(),reviewId:review.review.reviewId,expectedDraftVersion:'1',expectedSlot:{state:'absent'}}});
    assert.equal(plan.prepared,true);
    const done=await rpc('c06_finish',{auth:user.auth,ticket_id:plan.ticket_id,evaluation_deadline_at:new Date(Date.parse(plan.started_at)+7*86400000).toISOString(),deadline_calculation_version:'paper-evaluation-deadline-v1',timezone_database_version:process.env.FIXTURE_TZ});
    assert.equal(done.http,201);return done.receipt.result.sessionId;
  });
  stage='two C06 owners and observer';
  const first=await start(users[0]);
  stage='second C06';
  const ids=[first,await start(users[1])];
  stage='observer';
  assert.equal((await one('SELECT demo_delivery.consume_ready_demo_sessions() AS out')).out.activationRequests,2);
  stage='initial broker claim';
  assert.equal(await one("SELECT demo_delivery.claim_activation(ARRAY['polymarket']) AS x").then(r=>r.x),null);
  stage='receipt query';
  const receipts=await db.query('SELECT outbox_id request_id,session_id FROM demo_delivery.start_receipts');
  stage='closed C06 route registration';
  for(const name of ['registry.sql','c06.sql'])
    await db.exec(await readFile(new URL('routing/'+name,candidate),'utf8'));
  const ledgers=[randomUUID(),randomUUID()];
  for(const id of ledgers)await db.query('INSERT INTO pm_route.ledgers VALUES($1,true)',[id]);
  const requestId=sid=>receipts.rows.find(r=>r.session_id===sid).request_id;
  const assign=(request,id)=>one('SELECT pm_route.assign_c06($1,$2) AS route',[request,id]);
  const route=(auth,sid)=>tx('polygon_executor',()=>rpc('pm_financial_route_v1',{auth,session_id:sid}));
  await assert.rejects(assign(randomUUID(),ledgers[0]),error=>error.code==='55000');
  for(const [index,sid] of ids.entries()){
    const request=requestId(sid), ledger=ledgers[index], user=users[index];
    assert.equal((await route(user.auth,sid)).ledgerId,null);
    assert.deepEqual(await assign(request,ledger),{route:ledger});
    assert.deepEqual(await assign(request,ledger),{route:ledger});
    assert.deepEqual(await route(user.auth,null),{http:200,sessionId:sid,ownerId:user.uid,ledgerId:ledger,imported:false});
    assert.equal((await route(users[1-index].auth,sid)).http,404);
    await assert.rejects(assign(request,ledgers[1-index]),error=>error.code==='55000');
    await assert.rejects(tx('polygon_executor',()=>assign(request,ledger)),error=>error.code==='42501');
  }
  stage='prepare scoped writers';
  const prepare=await readFile(new URL('prepare.sql',candidate),'utf8');
  const status=await readFile(new URL('read-prepared.sql',candidate),'utf8');
  const staged={
    ...pins,...release,release_wallet:wallet,
    writer_scram:'SCRAM-SHA-256$4096:YWJjZA==$YWJjZA==:YWJjZA==',
    issuer_scram:'SCRAM-SHA-256$4096:ZWZnaA==$ZWZnaA==:ZWZnaA==',
  };
  const makeAnchor=()=>JSON.stringify({header:{number:'101',hash:'0x'+'b'.repeat(64),parentHash:'0x'+'a'.repeat(64),timestampSeconds:String(Math.floor(Date.now()/1000)-20)},observedAt:new Date().toISOString(),digest:'c'.repeat(64)});
  function normalize(s, v, sid) {
    return sql(s,v).replace(/\\gset/g,';').replaceAll(':"scoped_writer"','polygon_live_writer_'+sid.replaceAll('-',''));
  }
  async function prepareSeat(sid, changes={}) {
    const request_id=receipts.rows.find(r=>r.session_id===sid).request_id;
    try{await db.exec(normalize(prepare,{...staged,request_id,anchor_material:makeAnchor(),...changes},sid));}
    catch(e){await db.exec('ROLLBACK');throw e;}
  }
  const lookup=async (sid,owner_id)=>{
    const request_id=receipts.rows.find(r=>r.session_id===sid).request_id;
    return (await db.exec(sql(status,{...staged,request_id,owner_id})))[3].rows[0]?.jsonb_build_object;
  };
  stage='guard wrong manifest, no partial write';
  await assert.rejects(prepareSeat(ids[1],{manifest_sha256:'d'.repeat(64)}),e=>e.code==='55000');
  assert.equal((await one('SELECT count(*)::int x FROM polygon_live_activity.assignments')).x,0);
  stage='exact prepare SQL for both sessions';
  await prepareSeat(ids[0]);await prepareSeat(ids[1]);
  assert.equal((await one('SELECT count(*)::int x FROM polygon_live_activity.assignments')).x,2);
  assert.equal((await one('SELECT count(*)::int x FROM polygon_live_activity.operations')).x,6);
  assert.equal((await one('SELECT count(*)::int x FROM polygon_buy.verified_quotes')).x,0);
  assert.equal((await one("SELECT count(*)::int x FROM polygon.funding_flows WHERE kind<>'initial'")).x,0);
  assert.equal((await one("SELECT count(*)::int x FROM polygon.paper_sessions WHERE version=1 AND control_state='copying_not_connected'")).x,2);
  await assert.rejects(prepareSeat(ids[1]));
  assert.equal((await one('SELECT count(*)::int x FROM polygon_live_activity.operations')).x,6);
  assert.equal(await lookup(ids[1],users[0].uid),undefined);
  const prepared=await lookup(ids[1],users[1].uid);
  assert.equal(prepared.activationAnchor.number,'101');
  assert.equal(prepared.queueBound,false);
  assert.equal(prepared.serviceConfirmed,false);
  stage='broker claim and profile invariant';
  await one('SELECT demo_delivery.consume_ready_demo_sessions()');
  const c1=(await one("SELECT demo_delivery.claim_activation(ARRAY['polymarket']) AS x")).x;
  const c2=(await one("SELECT demo_delivery.claim_activation(ARRAY['polymarket']) AS x")).x;
  assert.ok(c1 && c2 && c1.sessionId!==c2.sessionId);
  await assert.rejects(tx('polygon_executor',()=>one(
    'SELECT demo_delivery.activation_runtime_profile($1,$2)',[c1.requestId,c1.token])),
    error=>error.code==='42501');
  for(const [claim,other] of [[c1,c2],[c2,c1]]){
    const p=(await one('SELECT demo_delivery.activation_runtime_profile($1,$2) AS x',[claim.requestId,claim.token])).x;
    assert.equal(p.ownerId,users[ids.indexOf(claim.sessionId)].uid);
    assert.deepEqual(p.fixedDebit,{n:'10',d:'1'});
    assert.equal((await one('SELECT demo_delivery.activation_runtime_profile($1,$2) AS x',[claim.requestId,other.token])).x,null);
  }
  console.log('PASS exact venue preimage, 2 confirmed C06 owners, profile enrollment, recheck, separate lease and denial; no trades issued');
} catch(error){console.error(JSON.stringify({stage,message:error.message,code:error.code,detail:error.detail,where:error.where})); process.exitCode=1;}
finally {if(connection)await connection.close();await rm(dataDir,{recursive:true,force:true});}
