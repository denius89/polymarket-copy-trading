// Native, local-only financial-core workload. One private cluster and the same
// accounts survive every wave. A retained book is released once per wave.
import assert from 'node:assert/strict';
import {execFile} from 'node:child_process';
import {createHash, randomUUID} from 'node:crypto';
import {appendFile, mkdtemp, readFile, rm} from 'node:fs/promises';
import {tmpdir, cpus, totalmem} from 'node:os';
import {join, resolve} from 'node:path';
import {setTimeout as delay} from 'node:timers/promises';
import {promisify} from 'node:util';
import pg from 'pg';

const [bin, ladder = '72,100,250,1000', wavesText = '3', statePlan = 'stock',
    writersText = '1', order = 'fixed', mode = 'ladder', databasesText = '1', ...extra] = process.argv.slice(2);
const writers = Number(writersText);
const sustained = mode === 'sustained';
const databases = Number(databasesText);
const nativeRational = ['rational','bound'].includes(statePlan);
const singleCall = statePlan === 'atomic';
const sealedTail = ['sealed','atomic','rational','bound'].includes(statePlan);
const flushGraph = ['flushed','grouped','sealed','atomic','rational','bound'].includes(statePlan);
const sizes = ladder.split(',').map(Number);
const waves = Number(wavesText);
assert.ok(bin && !extra.length && ['stock','cached','flushed','grouped','sealed','atomic','rational','bound'].includes(statePlan) && sizes.every((n,i) => Number.isInteger(n) && n >= 2 && n <= 1000 && (!i || n > sizes[i-1]))
    && Number.isInteger(waves) && waves >= 2 && waves * sizes.length <= 16
    && Number.isInteger(writers) && writers >= 1 && writers <= 16 && ['fixed','least-served'].includes(order)
    && [1,2,4,8,16].includes(databases) && writers % databases === 0
    && (mode === 'ladder' || (sustained && sizes.length === 1 && Math.ceil(sizes[0]*1.3) <= 1000)),
    'Usage: node polygon-retained-portfolio-load.mjs LOCAL_POSTGRES_BIN [72,100,250,1000] [3] [stock|cached|flushed|grouped|sealed|atomic|rational|bound] [1–16] [fixed|least-served] [ladder|sustained] [1|2|4|8|16 databases]');
const book = JSON.parse(await readFile(new URL('./polymarket-taker-replay.json',import.meta.url)));
const twoMarkets = process.env.CCT_PM_PORTFOLIO_TWO_MARKETS === '1';
const hash = value => createHash('sha256').update(value).digest('hex');
const core = new URL('../staff-q06-local/kit/polygon-live-buy-compose-20261113/core/',import.meta.url);
const work = await mkdtemp(join(tmpdir(),'cct-pm-portfolios-'));
const data = join(work,'pg');
const pgCommand = (name,args) => promisify(execFile)(resolve(bin,name),args);
const start = () => pgCommand('pg_ctl',['start','-D',data,'-l',join(work,'postgres.log'),'-w']);
const stop = () => pgCommand('pg_ctl',['stop','-D',data,'-m','fast','-w']);
const open = async (database='postgres') => {
    const client = new pg.Client({host:work,port:5432,database,user:'postgres'});
    await client.connect();
    return client;
};
const rational = n => ({n:String(n),d:'1'});
// Reserve a measured commit budget inside the original two-second window.
const commitBudgetMs = 25;
const accounts = [], cohortReports = [], routes = [], definitions = {};
const readQuote = hash(JSON.stringify(book.quote));
const profileFunctions = process.env.CCT_PM_PORTFOLIO_PROFILE_FUNCTIONS === '1';
let db, running = false, seedHeadMs = 0;

async function grow(size) {
    for (let routeIndex = 0; routeIndex < routes.length; routeIndex++) {
        const route = routes[routeIndex];
        const target = Math.ceil((size - routeIndex) / routes.length);
        while (route.accounts.length < target) {
            const batch = Array.from({length:Math.min(target-route.accounts.length,32)}, () =>
                ({sid:randomUUID(),history:[]}));
            await route.admin.query('BEGIN ISOLATION LEVEL SERIALIZABLE');
            await route.admin.query(`SELECT live_buy_core.bootstrap(sid,gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),
                live_buy_core.q(200,1),live_buy_core.q(200,1),live_buy_core.q(200,1),'Europe/Warsaw')
                FROM unnest($1::uuid[]) AS u(sid)`,[batch.map(account => account.sid)]);
            await route.admin.query('COMMIT');
            if (sealedTail) {
                const start = performance.now();
                await route.admin.query('BEGIN ISOLATION LEVEL SERIALIZABLE');
                const {rows:[result]} = await route.admin.query(`
                    SELECT bool_and(live_buy_core.portfolio_seed_verified_head(sid)) seeded
                    FROM unnest($1::uuid[]) AS u(sid)`,[batch.map(account => account.sid)]);
                assert.equal(result.seeded,true);
                await route.admin.query('COMMIT');
                seedHeadMs += performance.now() - start;
            }
            route.accounts.push(...batch);
            accounts.push(...batch);
        }
    }
    assert.equal(accounts.length, size);
}

async function purchase(writer,account,wave,observation,expiry) {
    const before = account.history.length;
    const version = 1 + before*2;
    const revision = randomUUID();
    const suffix = twoMarkets && wave % 2 === 0 ? ':replay-second' : '';
    const conditionId = book.condition + suffix;
    const tokenId = book.token + suffix;
    const request = {commandId:randomUUID(),intentId:randomUUID(),observationId:observation,
        expectedVersion:String(version),conditionId,tokenId,sizingRevisionId:revision,
        admissionRevisionId:revision,evidenceRef:`retained:${wave}:${readQuote}`,desiredNotional:rational(20),
        fullQuantity:book.quote.quantity,quantityStep:{n:'1',d:'1000000'},priceCap:book.fixturePriceCap,
        feeCashBound:book.quote.cashFee,delayMs:'0'};
    const settleCommand = randomUUID();
    const settle = {commandId:settleCommand,intentId:request.intentId,expectedVersion:String(version+1),
        confirmationId:randomUUID(),evidenceRef:request.evidenceRef,fills:[{fillId:randomUUID(),
            price:book.quote.price,quantityGross:book.quote.quantity,quantityFee:rational(0),cashFee:book.quote.cashFee}]};
    await writer.query('BEGIN ISOLATION LEVEL SERIALIZABLE');
    try {
        let timed = performance.now();
        if (singleCall) {
            const {rows:[{result}]} = await writer.query(
                'SELECT live_buy_core.portfolio_purchase_once($1,$2,$3,$4,$5) result',
                [account.sid,request,settle,expiry,commitBudgetMs]);
            const commitStarted = performance.now();
            await writer.query('COMMIT');
            account.history.push({settle:result.request,receipt:result.receipt,conditionId,tokenId});
            return {reserveMs:result.reserveMs,settleMs:result.settleMs,constraintsMs:result.constraintsMs,
                usedTail:result.usedTail,commitMs:performance.now()-commitStarted};
        }
        if (sealedTail) {
            const {rows:[begun]} = await writer.query(
                'SELECT live_buy_core.portfolio_begin_tail($1,$2,$3) begun',
                [account.sid,request,settleCommand]);
            assert.equal(begun.begun,true);
        }
        await writer.query('SELECT live_buy_core.reserve($1,$2)',[account.sid,request]);
        const reserveMs = performance.now() - timed;
        const {rows:[{millis}]} = await writer.query(`SELECT ceil(extract(epoch from admitted_at)*1000)::bigint AS millis
            FROM live_buy_core.intents WHERE session_id=$1 AND id=$2`,[account.sid,request.intentId]);
        // The API requires millisecond timestamps. Choose the first representable
        // instant after admission and wait at most a clock tick if it is ahead.
        if (Number(millis)>Date.now()) await delay(Number(millis)-Date.now());
        settle.fills[0].executedAt = new Date(Number(millis)).toISOString();
        timed = performance.now();
        const {rows:[{receipt}]} = await writer.query('SELECT live_buy_core.settle($1,$2) AS receipt',[account.sid,settle]);
        const settleMs = performance.now() - timed;
        timed = performance.now();
        let usedTail = false;
        if (sealedTail) {
            const {rows:[ended]} = await writer.query('SELECT live_buy_core.portfolio_finish_tail($1) used',[account.sid]);
            usedTail = ended.used;
        } else if (flushGraph) {
            await writer.query('SELECT live_buy_core.flush_portfolio_graph($1)', [account.sid]);
        }
        await writer.query('SET CONSTRAINTS ALL IMMEDIATE');
        const constraintsMs = performance.now() - timed;
        const {rows:[{fresh}]} = await writer.query(
            "SELECT clock_timestamp() + $2::int * interval '1 millisecond' < $1::timestamptz AS fresh",
            [expiry,commitBudgetMs]);
        if (!fresh) {
            await writer.query('ROLLBACK');
            return null;
        }
        timed = performance.now();
        await writer.query('COMMIT');
        account.history.push({settle,receipt,conditionId,tokenId});
        return {reserveMs,settleMs,constraintsMs,usedTail,commitMs:performance.now()-timed};
    } catch (error) {
        await writer.query('ROLLBACK');
        if (singleCall && error.code === 'P0001' && error.message === 'Replay order book expired') return null;
        throw error;
    }
}

async function audit() {
    const reports = await Promise.all(routes.map(route => route.admin.query(`SELECT h.session_id, h.version::int, sn.data->'freeCash' AS cash,
        sn.data->'reservedCash' AS reserve, sn.data->'cashExpenses' AS fees,
        sn.data->'positions' AS holdings,
        (SELECT count(*)::int FROM live_buy_core.positions p WHERE p.session_id=h.session_id) AS positions,
        (SELECT count(*)::int FROM live_buy_core.executions e WHERE e.session_id=h.session_id) AS purchases,
        (SELECT count(*)::int FROM live_buy_core.receipts r WHERE r.session_id=h.session_id AND r.kind='settle') AS receipts,
        (SELECT count(*)::int FROM live_buy_core.journal_entries j WHERE j.session_id=h.session_id
          AND j.account='paper_cash' AND j.asset='virtual_USD') AS debits,
        NOT EXISTS(SELECT FROM live_buy_core.journal_entries j WHERE j.session_id=h.session_id AND j.account='paper_cash'
            AND (j.asset<>'virtual_USD' OR j.amount<>live_buy_core.q(-10,1))) AS exact_debits
        FROM live_buy_core.heads h JOIN live_buy_core.snapshots sn USING(session_id,version)`)));
    const rows = reports.flatMap(report => report.rows);
    const byId = new Map(rows.map(row => [row.session_id,row]));
    assert.equal(byId.size,accounts.length);
    assert.equal(rows.length,accounts.length);
    const distribution = {};
    let purchases=0, repeatOwners=0;
    for (const {sid,history} of accounts) {
        const row=byId.get(sid), count=history.length;
        assert.equal(row.version,1+2*count);
        assert.equal(row.exact_debits,true);
        assert.deepEqual([row.purchases,row.receipts,row.debits],[count,count,count]);
        assert.deepEqual(row.cash,rational(200-10*count));
        assert.deepEqual(row.reserve,rational(0));
        const byToken = new Map();
        for (const bought of history) byToken.set(bought.tokenId,(byToken.get(bought.tokenId)??0)+1);
        assert.equal(row.positions,byToken.size);
        assert.equal(row.holdings.length,byToken.size);
        const fee = book.quote.cashFee;
        assert.equal(BigInt(row.fees.n)*BigInt(fee.d),BigInt(fee.n)*BigInt(count)*BigInt(row.fees.d));
        for (const position of row.holdings) {
            const copies = byToken.get(position.tokenId);
            assert.ok(copies>0);
            const quantity = book.quote.quantity;
            assert.equal(BigInt(position.quantity.n)*BigInt(quantity.d),
                BigInt(quantity.n)*BigInt(copies)*BigInt(position.quantity.d));
            byToken.delete(position.tokenId);
        }
        assert.equal(byToken.size,0);
        purchases += count;
        if (count>1) repeatOwners++;
        distribution[count]=(distribution[count]??0)+1;
    }
    return {purchases,cashDebits:purchases,totalDebitedUsd:purchases*10,freeUsd:accounts.length*200-purchases*10,
        repeatOwners,distribution};
}

// Read per-backend counters outside the timed financial transaction. These are
// elapsed self times in PostgreSQL, aggregated across concurrent worker lanes.
async function profileWork(reset) {
    if (!profileFunctions) return undefined;
    await Promise.all(routes.flatMap(route => [route.admin,...route.pool])
        .map(client=>client.query('SELECT pg_stat_force_next_flush()')));
    if (reset) {
        await Promise.all(routes.map(route=>route.admin.query('SELECT pg_stat_reset()')));
        return;
    }
    const byName=new Map();
    const reports=await Promise.all(routes.map(route=>route.admin.query(`SELECT funcname,calls::int,self_time
        FROM pg_stat_user_functions WHERE schemaname='live_buy_core' AND calls>0`)));
    for (const {rows} of reports) for (const {funcname,calls,self_time} of rows) {
        const summary=byName.get(funcname) ?? {name:funcname,calls:0,selfMs:0};
        summary.calls+=calls;
        summary.selfMs+=self_time;
        byName.set(funcname,summary);
    }
    return [...byName.values()].sort((a,b)=>b.selfMs-a.selfMs).map(x=>({...x,selfMs:Math.round(x.selfMs)}));
}

async function wave(number) {
    await profileWork(true);
    const observation = randomUUID();
    const assignments = routes.map(route => {
        const planned = [...route.accounts];
        if (order === 'least-served') planned.sort((left, right) => left.history.length - right.history.length);
        return {route,planned,next:0};
    });
    const before = performance.now();
    const {rows:[{expiry}]} = await db.query("SELECT clock_timestamp()+interval '2 seconds' AS expiry");
    const latencies = [], financialStages = [];
    let rolledBack = 0, retries = 0, serializationExpired = 0, lateBookCommits = 0;
    const runWriter = async (writer, assignment) => {
        while (assignment.next < assignment.planned.length && Date.now() < expiry.getTime() - commitBudgetMs) {
            const account = assignment.planned[assignment.next++];
            for (;;) {
                try {
                    const committed = await purchase(writer, account, number, observation, expiry);
                    if (committed) {
                        latencies.push(performance.now() - before);
                        financialStages.push(committed);
                        if (Date.now() >= expiry.getTime()) lateBookCommits++;
                    } else {
                        rolledBack++;
                    }
                    break;
                } catch (error) {
                    if (error.code !== '40001') throw error;
                    if (Date.now() >= expiry.getTime() - commitBudgetMs) {
                        serializationExpired++;
                        break;
                    }
                    retries++;
                }
            }
        }
    };
    const merged = await Promise.allSettled(assignments.flatMap(assignment =>
        assignment.route.pool.map(writer => runWriter(writer,assignment))));
    const failure = merged.find(result => result.status === 'rejected');
    if (failure) throw failure.reason;
    latencies.sort((left, right) => left - right);
    const p95 = latencies[Math.ceil(latencies.length*.95)-1];
    const financialP95Ms = {};
    for (const stage of ['reserveMs','settleMs','constraintsMs','commitMs']) {
        const timings = financialStages.map(entry => entry[stage]).sort((a,b) => a-b);
        financialP95Ms[stage] = timings.length
            ? Number(timings[Math.ceil(.95*timings.length)-1].toFixed(3)) : null;
    }
    return {number,purchased:latencies.length,financialP95Ms,functions:await profileWork(false),
        certifiedTailCount:financialStages.filter(stage => stage.usedTail).length,within30s:latencies.filter(t=>t<=30000).length,
        lateBookCommits, serializationRetries:retries, serializationExpired,
        expiredDuringTransaction:rolledBack,expiredBeforeTransaction:assignments.reduce((total,assignment) =>
            total + assignment.planned.length - assignment.next,0),
        commitP95Ms:p95===undefined?null:Math.round(p95),lastCommitMs:latencies.length?Math.round(latencies.at(-1)):null,
        audit:await audit()};
}

try {
    await pgCommand('initdb',['-D',data,'-U','postgres','-A','trust','--locale=C','--encoding=UTF8']);
    await appendFile(join(data,'postgresql.conf'),`\nlisten_addresses = ''\nunix_socket_directories = '${work.replaceAll("'","''")}'\nunix_socket_permissions = 0700\nmax_connections = ${Math.max(25,1+databases+writers+3)}\n`);
    if (profileFunctions) await appendFile(join(data,'postgresql.conf'),"track_functions = 'all'\n");
    // Long serializable runs retain more predicate locks as each account's
    // receipt indexes grow. Size the private cluster for the entire run.
    if (sustained || databases > 8) {
        await appendFile(join(data,'postgresql.conf'),'max_pred_locks_per_transaction = 256\n');
    }
    await start(); running=true; db=await open();
    const schemaFiles = ['001-core.sql','002-state.sql','003-write.sql','004-integrity.sql']
        .map(name => ({name,url:new URL(name,core)}));
    if (statePlan !== 'stock') {
        const name = 'polygon-portfolio-cached-state.sql';
        schemaFiles.push({name,url:new URL(name,import.meta.url)});
    }
    if (flushGraph) {
        const name = 'polygon-portfolio-graph-flush.sql';
        schemaFiles.push({name,url:new URL(name,import.meta.url)});
    }
    if (nativeRational) {
        const name = 'polygon-portfolio-native-rational.sql';
        schemaFiles.push({name,url:new URL(name,import.meta.url)});
    }
    if (statePlan === 'bound') {
        const name = 'polygon-portfolio-bound-arithmetic.sql';
        schemaFiles.push({name,url:new URL(name,import.meta.url)});
    }
    if (sealedTail) {
        const sealedSources = ['polygon-portfolio-graph-tail-research.sql'];
        if (singleCall) sealedSources.push('polygon-portfolio-atomic-purchase.sql');
        sealedSources.push('polygon-portfolio-graph-tail-seal.sql');
        for (const name of sealedSources) schemaFiles.push({name,url:new URL(name,import.meta.url)});
    }
    for (const source of schemaFiles) {
        source.sql = await readFile(source.url,'utf8');
        definitions[source.name] = hash(source.sql);
    }
    if (statePlan === 'grouped') {
        // Leave the composed replay installer untouched. Reuse exactly its
        // state function after our private cached stock function was pinned.
        const name = 'polygon-scale-grouped-state.sql';
        const source = await readFile(new URL(name,import.meta.url),'utf8');
        const parts = source.split(/(^CREATE OR REPLACE FUNCTION live_buy_core\.compute_state_at\()/m);
        assert.equal(parts.length,3);
        const guardedBody = parts[2].trimEnd();
        assert.ok(guardedBody.endsWith('COMMIT;'));
        const statement = parts[1] + guardedBody.slice(0,-'COMMIT;'.length);
        definitions[name] = hash(statement);
        schemaFiles.push({name,sql:statement});
    }
    const {rows:[{server_version}]}=await db.query('SHOW server_version');
    const {rows:[{max_pred_locks_per_transaction}]}=await db.query('SHOW max_pred_locks_per_transaction');
    assert.equal((await db.query('SHOW session_replication_role')).rows[0].session_replication_role,'origin');
    assert.equal((await db.query('SELECT inet_server_addr() AS addr')).rows[0].addr,null);
    for (let index = 0; index < databases; index++) {
        const database = databases === 1 ? 'postgres' : 'pm_portfolio_' + index;
        if (databases > 1) await db.query('CREATE DATABASE ' + database);
        const route = {database,admin:await open(database),pool:[],accounts:[]};
        routes.push(route);
        for (const source of schemaFiles) await route.admin.query(source.sql);
        for (let slot = 0; slot < writers / databases; slot++) route.pool.push(await open(database));
    }
    let sustainedElapsedMs;
    if (sustained) {
        const size = sizes[0];
        await grow(size);
        const group = {subscribers:size,waves:[]};
        const start = performance.now();
        const intervalMs = 120_000;
        for (let number = 1; number <= 15; number++) {
            await delay(Math.max(0, start + (number - 1) * intervalMs - performance.now()));
            const result = await wave(number);
            group.waves.push(result);
            console.error(JSON.stringify({subscribers:size,purchased:result.purchased,number}));
        }
        cohortReports.push(group);
        const burstSize = Math.ceil(1.3 * size);
        await grow(burstSize);
        await delay(Math.max(0, start + 15 * intervalMs - performance.now()));
        const burst = await wave(16);
        sustainedElapsedMs = Math.round(performance.now() - start);
        cohortReports.push({subscribers:burstSize,burst:true,waves:[burst]});
        console.error(JSON.stringify({subscribers:burstSize,purchased:burst.purchased,number:16,burst:true}));
    } else {
        let waveNumber = 0;
        for (const size of sizes) {
            await grow(size);
            const group = {subscribers:size,waves:[]};
            for (let index = 0; index < waves; index++) group.waves.push(await wave(++waveNumber));
            cohortReports.push(group);
        }
    }
    const beforeRestart = await audit();
    let interruptedReservationRolledBack;
    if (sealedTail) {
        const sample = routes.find(route => route.accounts.some(account => account.history.length > 0));
        const first = sample.accounts.find(account => account.history.length > 0);
        const {rows:[current]} = await sample.admin.query(`SELECT i.request,h.version AS head
            FROM live_buy_core.intents i JOIN live_buy_core.heads h USING(session_id)
            WHERE i.session_id=$1 ORDER BY i.version LIMIT 1`,[first.sid]);
        const request = {...current.request,commandId:randomUUID(),intentId:randomUUID(),
            observationId:randomUUID(),expectedVersion:current.head};
        const interrupted = await open(sample.database);
        try {
            await interrupted.query('BEGIN ISOLATION LEVEL SERIALIZABLE');
            await interrupted.query('SELECT live_buy_core.reserve($1,$2)',[first.sid,request]);
            const {rows:[uncommitted]} = await interrupted.query(
                'SELECT count(*)::int AS own FROM live_buy_core.receipts WHERE session_id=$1 AND command_id=$2',
                [first.sid,request.commandId]);
            assert.equal(uncommitted.own,1);
        } finally {
            // Close an open transaction before it can expose a partial reserve.
            await interrupted.end();
        }
        const {rows:[visible]} = await sample.admin.query(
            'SELECT count(*)::int AS count FROM live_buy_core.receipts WHERE session_id=$1 AND command_id=$2',
            [first.sid,request.commandId]);
        assert.equal(visible.count,0);
        assert.deepEqual(await audit(),beforeRestart);
        interruptedReservationRolledBack = true;
    }
    for (const route of routes) {
        await Promise.all(route.pool.splice(0).map(writer => writer.end()));
        await route.admin.end();
        route.admin = null;
    }
    await db.end(); db=null; await stop(); running=false; await start(); running=true; db=await open();
    let replays = 0;
    for (const route of routes) {
        route.admin = await open(route.database);
        for (const account of route.accounts) for (const {settle,receipt} of account.history) {
            await route.admin.query('BEGIN ISOLATION LEVEL SERIALIZABLE');
            const result = await route.admin.query('SELECT live_buy_core.settle($1,$2) AS receipt',[account.sid,settle]);
            assert.deepEqual(result.rows[0].receipt,receipt);
            await route.admin.query('COMMIT');
            replays++;
        }
    }
    const final=await audit();
    assert.deepEqual(final,beforeRestart);
    assert.equal(final.purchases,replays);
    let subsequentInvalidChangeRejected;
    if (flushGraph) {
        const route = routes.find(entry => entry.accounts.some(account => account.history.length > 0));
        const bought = route.accounts.find(account => account.history.length > 0);
        const db = route.admin;
        await db.query('BEGIN ISOLATION LEVEL SERIALIZABLE');
        try {
            await db.query('UPDATE live_buy_core.positions SET cost = cost WHERE session_id=$1', [bought.sid]);
            await db.query('SELECT live_buy_core.flush_portfolio_graph($1)', [bought.sid]);
            await db.query('SET CONSTRAINTS ALL DEFERRED');
            await db.query('UPDATE live_buy_core.positions SET cost = live_buy_core.q(0,1) WHERE session_id=$1',
                [bought.sid]);
            await assert.rejects(db.query('COMMIT'), {code:'23514', message:'incomplete financial graph'});
            subsequentInvalidChangeRejected = true;
        } finally {
            await db.query('ROLLBACK');
        }
        assert.deepEqual(await audit(), final);
    }
    if (order === 'fixed') assert.ok(final.repeatOwners>0,'Expected a fixed-order portfolio with multiple purchases');
    let comparedStockSnapshots;
    if (statePlan !== 'stock') {
        const comparisons = await Promise.all(routes.map(route => route.admin.query(`
            SELECT count(*)::int AS compared, count(*) FILTER(WHERE s.data IS DISTINCT FROM
            live_buy_core.portfolio_stock_state_at(s.session_id,s.version,s.id,live_buy_core.event_time(s.session_id,s.version)))::int AS differences
            FROM live_buy_core.snapshots s`)));
        comparedStockSnapshots = comparisons.reduce((total,result) => {
            assert.equal(result.rows[0].differences,0);
            return total + result.rows[0].compared;
        },0);
        assert.equal(comparedStockSnapshots,accounts.length+2*final.purchases);
    }
    let fullGraphAuditCount;
    if (sealedTail) {
        const audits = await Promise.all(routes.map(route => route.admin.query(`SELECT count(*)::int AS accounts,
            count(*) FILTER(WHERE live_buy_core.valid(h.session_id) IS DISTINCT FROM true)::int AS invalid
            FROM live_buy_core.heads h`)));
        fullGraphAuditCount = audits.reduce((total,report) => {
            assert.equal(report.rows[0].invalid,0);
            return total + report.rows[0].accounts;
        },0);
        assert.equal(fullGraphAuditCount,accounts.length);
        const sample = routes.find(route => route.accounts.some(account => account.history.length > 0));
        const first = sample.accounts.find(account => account.history.length > 0);
        const verification = sample.admin;
        const {rows:[previous]} = await verification.query(`SELECT i.id, i.request, h.version AS head
            FROM live_buy_core.intents i JOIN live_buy_core.heads h USING(session_id)
            WHERE i.session_id=$1 ORDER BY i.version LIMIT 1`,[first.sid]);
        const proposed = {...previous.request,commandId:randomUUID(),intentId:randomUUID(),
            observationId:randomUUID(),expectedVersion:previous.head};
        await verification.query('BEGIN ISOLATION LEVEL SERIALIZABLE');
        try {
            const {rows:[begun]} = await verification.query(
                'SELECT live_buy_core.portfolio_begin_tail($1,$2,$3) begun',[first.sid,proposed,randomUUID()]);
            assert.equal(begun.begun,true);
            await verification.query(`INSERT INTO live_buy_core.journal_entries
                VALUES($1,$2,'virtual_USD','fixture_late_entry',live_buy_core.q(1,1))`,[first.sid,previous.id]);
            const {rows:[noted]} = await verification.query(
                'SELECT dirty FROM live_buy_core.portfolio_tail_attempt WHERE sid=$1',[first.sid]);
            assert.equal(noted.dirty,true);
            await assert.rejects(verification.query('SELECT live_buy_core.portfolio_finish_tail($1)',[first.sid]),
                {code:'23514',message:'incomplete financial graph'});
        } finally {
            await verification.query('ROLLBACK');
        }
        assert.deepEqual(await audit(),final);
        const enabled = async () => (await verification.query(
            'SELECT live_buy_core.portfolio_tail_enabled() enabled')).rows[0].enabled;
        assert.equal(await enabled(),true);
        await verification.query("SET DateStyle TO 'SQL, DMY'");
        assert.equal(await enabled(),false);
        await verification.query('RESET DateStyle');
        assert.equal(await enabled(),true);
        await verification.query('CREATE TEMP TABLE portfolio_tail_contract_changed (id int)');
        assert.equal(await enabled(),false);
    }
    let originalArithmeticAudit;
    if (nativeRational) {
        // Independent comparison after restart, with all replaced arithmetic
        // definitions restored. DDL and certificate revocation are rolled back.
        const reports = await Promise.all(routes.map(async ({admin}) => {
            await admin.query('BEGIN');
            try {
                const names = ['portfolio_stock_q','portfolio_stock_valid_q'];
                if (statePlan === 'bound') names.push('portfolio_stock_addq','portfolio_stock_cmp');
                const {rows:definitions} = await admin.query(`SELECT pg_get_functiondef(p.oid) AS ddl
                    FROM pg_proc p WHERE p.pronamespace='live_buy_core'::regnamespace
                    AND p.proname=ANY($1) ORDER BY array_position($1::text[],p.proname::text)`,[names]);
                assert.equal(definitions.length,names.length);
                for (const {ddl} of definitions) await admin.query(ddl.replaceAll('live_buy_core.portfolio_stock_','live_buy_core.'));
                const {rows:[result]} = await admin.query(`SELECT
                    (SELECT count(*)::int FROM live_buy_core.snapshots) AS snapshots,
                    (SELECT count(*)::int FROM live_buy_core.snapshots s WHERE s.data IS DISTINCT FROM
                      live_buy_core.portfolio_stock_state_at(s.session_id,s.version,s.id,
                        live_buy_core.event_time(s.session_id,s.version))) AS differences,
                    (SELECT count(*)::int FROM live_buy_core.heads) AS accounts,
                    (SELECT count(*)::int FROM live_buy_core.heads h WHERE live_buy_core.valid(h.session_id) IS DISTINCT FROM true) AS invalid`);
                assert.equal(result.differences,0);
                assert.equal(result.invalid,0);
                return result;
            } finally {
                await admin.query('ROLLBACK');
            }
        }));
        originalArithmeticAudit={accounts:reports.reduce((n,x)=>n+x.accounts,0),snapshots:reports.reduce((n,x)=>n+x.snapshots,0)};
        assert.equal(originalArithmeticAudit.accounts,accounts.length);
        assert.equal(originalArithmeticAudit.snapshots,comparedStockSnapshots);
    }
    let frozenTailTimings;
    if (process.env.CCT_PM_PORTFOLIO_RESEARCH_TAIL === '1') {
        assert.ok(flushGraph, 'Tail timing requires the reconciled flushed fixture');
        if (!sealedTail) {
            const research = await readFile(new URL('polygon-portfolio-graph-tail-research.sql',import.meta.url),'utf8');
            definitions['polygon-portfolio-graph-tail-research.sql'] = hash(research);
            for (const route of routes) await route.admin.query(research);
        }
        frozenTailTimings = [];
        const samples = new Map();
        for (const route of routes) {
            for (const account of route.accounts) {
                if (account.history.length>0 && !samples.has(account.history.length)) {
                    samples.set(account.history.length,{route,account});
                }
            }
        }
        for (const purchases of [...samples.keys()].sort((left,right) => left-right)) {
            const {route,account} = samples.get(purchases);
            const validation = async (tail=false) => {
                const start = performance.now();
                const {rows:[result]} = await route.admin.query(tail
                    ? 'SELECT live_buy_core.research_tail_valid($1,$2) valid'
                    : 'SELECT live_buy_core.valid($1) valid',
                    tail ? [account.sid,1 + 2*(purchases-1)] : [account.sid]);
                assert.equal(result.valid,true);
                return Number((performance.now()-start).toFixed(3));
            };
            await validation();
            await validation(true);
            const fullMs = [await validation(),await validation()];
            const tailMs = [await validation(true),await validation(true)];
            frozenTailTimings.push({purchases,fullMs,tailMs});
        }
    }
    const lateBookCommits = cohortReports.reduce((count,group) =>
        count + group.waves.reduce((subtotal,result) => subtotal + result.lateBookCommits,0),0);
    if (lateBookCommits > 0) process.exitCode = 1;
    console.log(JSON.stringify({statePlan,originalArithmeticAudit,profileFunctions,comparedStockSnapshots,subsequentInvalidChangeRejected,mode,sustainedElapsedMs,
        fullGraphAuditCount,twoMarkets,interruptedReservationRolledBack,seedHeadMs:Math.round(seedHeadMs),lateBookCommits,commitBudgetMs,frozenTailTimings,profile:'retained-native-financial-core',server_version,order,
        cpu:cpus()[0].model,logicalCpus:cpus().length,memoryBytes:totalmem(),writers,databases,maxPredicateLocks:Number(max_pred_locks_per_transaction),bookLifetimeMs:2000,
        bookDigest:readQuote,definitions,cohorts:cohortReports,final,replayedAfterServerRestart:replays},null,2));
} finally {
    try {
        await Promise.allSettled(routes.flatMap(route =>
            [...route.pool, ...(route.admin ? [route.admin] : [])].map(connection => connection.end())));
        await db?.end();
    } finally {
        if (running) await stop();
        await rm(work,{recursive:true,force:true});
    }
}
