import {performance} from 'node:perf_hooks';
import type {Pool, PoolClient, QueryConfig, QueryResult} from 'pg';
import {StorageRecordUnavailable, StorageUnavailable} from '../storage/transaction.ts';
import {InputError, exactObject} from '../http/input.ts';

/** Accept only the owner and session already verified by source Auth.
 * The dedicated connection must use the peer-only reader role.
 */
export async function readDedicatedRecent(
  pool: Pick<Pool,'connect'>, ownerId: string, sessionId: string, started: number,
): Promise<unknown> {
  const remaining=()=>{
    const ms=Math.floor(started+5000-performance.now());
    if(!Number.isFinite(ms)||ms<1)throw new StorageUnavailable();
    return ms;
  };
  let client: PoolClient|undefined;
  let expired=false;
  let timer: ReturnType<typeof setTimeout>|undefined;
  let committed=false;
  try {
    const work=async()=>{
      const acquired=await pool.connect();
      if(expired){acquired.release(true);throw new StorageUnavailable();}
      client=acquired;
      const query=(text:string,values?:string[]): Promise<QueryResult> => {
        if(expired)throw new StorageUnavailable();
        const config:QueryConfig & {query_timeout:number}={text,values,query_timeout:remaining()};
        return acquired.query(config);
      };
      await query('BEGIN ISOLATION LEVEL SERIALIZABLE READ ONLY');
      await query("SELECT set_config('statement_timeout',$1,true),set_config('lock_timeout',$1,true)",[String(remaining())]);
      const {rows}=await query('SELECT polygon_pair_activity.read_confirmed($1::uuid,$2::uuid) AS reply',[ownerId,sessionId]);
      if(rows.length!==1||!rows[0].reply)throw new StorageRecordUnavailable();
      const result:unknown=rows[0].reply;
      await query('COMMIT');
      committed=true;
      return result;
    };
    const timeout=new Promise<never>((_,reject)=>{
      timer=setTimeout(()=>{expired=true;reject(new StorageUnavailable());},remaining());
    });
    const result=await Promise.race([work(),timeout]);
    if(result&&typeof result==='object'&&'reason'in result){
      let refusal:Record<string,unknown>;
      try{refusal=exactObject(result,['http','reason']);}catch{throw new StorageRecordUnavailable();}
      if(refusal.http===404&&refusal.reason==='RESOURCE_NOT_FOUND')throw new InputError(404,'RESOURCE_NOT_FOUND');
      throw new StorageRecordUnavailable();
    }
    return result;
  } finally {
    if(timer!==undefined)clearTimeout(timer);
    client?.release(!committed);
  }
}
