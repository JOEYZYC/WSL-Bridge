// Relay generations are random equality tags. Neither a PID nor a credential
// crosses the RPC boundary. A generation by itself grants no server access.
// No service process or timer runs merely because the plugin is loaded.
export const targets=Object.freeze(['Ubuntu-24_04'])
export const rpcID='workstation.wsl-status'
export const systems=['running','stopped','unknown'], relays=['verified','unknown']
export const services=['unchecked','ready','denied','version','unconfirmed','expired']
export const localInterval=30000, checkInterval=60000, freshness=120000
export const unknown=()=>({system:'unknown',relay:'unknown',service:'unchecked',generation:null,evidence:null,validForMs:0})
export const validGeneration=g=>typeof g==='string' && /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/.test(g)
export const validTarget=input=>!!input && !Array.isArray(input) && Object.keys(input).length===1 &&
  Object.hasOwn(input,'target') && targets.includes(input.target)
export const validCheck=input=>!!input && !Array.isArray(input) && Object.keys(input).length===2 &&
  Object.hasOwn(input,'target') && targets.includes(input.target) && Object.hasOwn(input,'generation') && validGeneration(input.generation)

export function monitor(sample,now=()=>performance.now(),quota={next:0}) {
  let active,lastLocal=-Infinity,seen='',generation=null,evidence=null,system='unknown',service='unchecked',until=0
  const snapshot=()=>{
    const at=now(), left=Math.max(0,Math.ceil(until-at))
    const retryAfterMs=Math.max(0,Math.min(checkInterval,Math.ceil(quota.next-at)))
    return {system,relay:seen?'verified':'unknown',generation,evidence,service:evidence && !left?'expired':service,validForMs:left,retryAfterMs}
  }
  async function run(mode) {
    let v
    try {v=await sample(mode,seen)} catch { /* read failed; never retain stale success */ }
    system=systems.includes(v?.system)?v.system:'unknown'
    const witness=system==='running' && typeof v.witness==='string' && /^\d{1,10}:\d{1,19}$/.test(v.witness)?v.witness:''
    const changed=seen!==witness
    if (changed) {generation=witness?crypto.randomUUID():null;evidence=null;until=0;service='unchecked'}
    seen=witness;lastLocal=now()
    if (mode==='check' && witness && !changed) {
      service=['ready','denied','version','unconfirmed'].includes(v.service)?v.service:'unconfirmed'
      // Each genuine check has new evidence, even if the value stays Ready.
      // Local observations and rate-limited reads only reuse it.
      evidence=crypto.randomUUID();until=now()+freshness
    }
    return snapshot()
  }
  async function get(mode,input,signal) {
    if (!(mode==='local'?validTarget(input):mode==='check' && validCheck(input))) throw Error('Invalid bridge status request')
    signal.throwIfAborted()
    if (mode==='check' && input.generation!==generation) return snapshot()
    if (active) {
      const join=mode==='local' || active.mode==='check'
      const result=await active.promise;signal.throwIfAborted()
      return join?result:get(mode,input,signal)
    }
    if (mode==='local' ? now()-lastLocal<localInterval/2 : now()<quota.next) return snapshot()
    if (mode==='check') quota.next=now()+checkInterval
    // The probe, including its bounded WSL list child, belongs to the server,
    // not to a mounted row. A lost waiter must not kill another caller's check.
    const promise=run(mode).finally(()=>{active=undefined});active={mode,promise}
    const result=await promise;signal.throwIfAborted();return result
  }
  return {get,drain:()=>active?.promise}
}

// The server may activate one plugin per location. Share the limiter across
// these locations, but not across distinct installations or server processes.
export function acquireMonitor(sample,source) {
  const key=Symbol.for('workstation.wsl-sidebar:'+source)
  const entry=globalThis[key]??={quota:{next:0},users:0}
  clearTimeout(entry.retire)
  const state=entry.state??=monitor(sample,()=>performance.now(),entry.quota)
  entry.users++;const owner=new AbortController()
  return {get:(mode,input,signal)=>state.get(mode,input,AbortSignal.any([owner.signal,signal])),async close(){
    if (owner.signal.aborted) return
    owner.abort()
    if (--entry.users===0) {
      await state.drain()
      if (!entry.users && globalThis[key]===entry && entry.state===state) {
        // Retire the witness and result with the registration, not the quota.
        // Otherwise unloading and immediately reactivating would bypass 60s.
        entry.state=undefined
        const left=entry.quota.next-performance.now()
        if (left<=0) delete globalThis[key]
        else entry.retire=setTimeout(()=>{if (!entry.users && globalThis[key]===entry) delete globalThis[key]},Math.ceil(left)).unref()
      }
    }
  }}
}

export function presentation(v) {
  const running=v.system==='running', relay=running && v.relay==='verified'
  const label={unchecked:'Not checked',ready:'Ready',denied:'Auth failed',version:'Version mismatch',unconfirmed:'Inconclusive',expired:'Check expired'}[v.service]??'Not checked'
  const system=running?'Running':v.system==='stopped'?'Not running':'Unknown'
  const tone=v.system==='stopped' || (relay && ['denied','version'].includes(v.service))?'red':relay && v.service==='ready'?'green':'muted'
  return {system,tone,address:relay?'127.0.0.1:17861':'—',service:relay?label:'—',canCheck:relay,
    summary:!running?system:!relay?'Relay unverified':label==='Not checked'?'Unverified':label}
}
