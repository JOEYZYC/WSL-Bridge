import {localInterval,checkInterval,freshness,systems,relays,services,validGeneration,unknown} from './status.mjs'

// One instance per visible section/session/location/target. Only enable()
// records consent; neither a successful poll nor a cached ready result can.
export function watchRow(request,update,clock=globalThis,now=()=>performance.now()) {
  const life=new AbortController()
  let mounted=false, busy, wake, expiry, state=unknown(), consent
  let lastEvidence=null, deadline=0
  let nextLocal=0, nextCheck=Infinity
  const publish=()=>update(state,busy,!!consent)
  function disarm() {
    consent?.controller.abort();consent=undefined;nextCheck=Infinity
  }
  function schedule() {
    clock.clearTimeout(wake)
    if (!mounted || busy) return
    wake=clock.setTimeout(()=>void refresh(nextCheck<=now()?'check':'local'),Math.max(0,Math.ceil(Math.min(nextCheck,nextLocal)-now())))
  }
  function accept(v,started) {
    if (!systems.includes(v?.system) || !relays.includes(v.relay) || !services.includes(v.service) ||
        (v.relay==='verified'?v.system!=='running' || !validGeneration(v.generation):v.generation!==null) ||
        (v.service==='unchecked'?v.evidence!==null:!validGeneration(v.evidence) || v.relay!=='verified') ||
        (v.retryAfterMs!==undefined && (!Number.isInteger(v.retryAfterMs) || v.retryAfterMs<0 || v.retryAfterMs>checkInterval)) ||
        !Number.isInteger(v.validForMs) || v.validForMs<0 || v.validForMs>freshness) throw Error('Invalid status')
    if (consent && v.generation!==consent.generation) disarm()
    // Set one conservative monotonic deadline per authenticated observation. A
    // slow poll must neither subtract its RTT again nor resurrect expired proof.
    if (v.evidence!==lastEvidence) {lastEvidence=v.evidence;deadline=started+v.validForMs}
    if (!v.validForMs || v.service==='expired') deadline=0
    const remaining=deadline-now()
    const dated=!['unchecked','expired'].includes(v.service)
    state={...v,service:dated && remaining<=0?'expired':v.service,validForMs:Math.max(0,remaining)}
    clock.clearTimeout(expiry)
    // Independent of polling, so a late/hung renewal cannot keep green indefinitely.
    if (dated && remaining>0) expiry=clock.setTimeout(()=>{
      state={...state,service:'expired',validForMs:0};publish()
    },remaining)
  }
  async function refresh(mode) {
    if (!mounted || busy || (mode==='check' && !consent)) return
    const permit=consent, started=now(), checking=mode==='check'
    busy=mode;publish()
    try {
      const signals=[life.signal,AbortSignal.timeout(checking?55000:35000)]
      if (checking) signals.push(permit.controller.signal)
      const v=await request(mode,AbortSignal.any(signals),checking?permit.generation:undefined)
      if (!mounted || (checking && permit!==consent)) return
      accept(v,started)
      // Old servers omit the hint. Never spin if quota expired during a slow check.
      if (checking && consent) nextCheck=now()+(v.retryAfterMs || checkInterval)
    } catch {
      if (!mounted || (checking && permit!==consent)) return
      clock.clearTimeout(expiry);state=unknown();disarm()
    } finally {
      busy=undefined;nextLocal=now()+localInterval
      if (mounted) {publish();schedule()}
    }
  }
  return {
    start(){if (!mounted && !life.signal.aborted) {mounted=true;return refresh('local')}},
    enable(){
      if (!mounted || busy || consent || !validGeneration(state.generation)) return
      consent={generation:state.generation,controller:new AbortController()}
      clock.clearTimeout(wake);return refresh('check')
    },
    disable(){if (consent) {disarm();publish();schedule()}},
    stop(){mounted=false;disarm();life.abort();clock.clearTimeout(wake);clock.clearTimeout(expiry)},
  }
}
