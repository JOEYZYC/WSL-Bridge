import assert from 'node:assert/strict'
import test from 'node:test'
import {monitor,targets,checkInterval,freshness,localInterval,unknown,acquireMonitor,presentation} from '../wsl-sidebar/sidebar/status.mjs'
import {watchRow} from '../wsl-sidebar/sidebar/watch-ui.mjs'

const target=targets[0], signal=new AbortController().signal
const ready={system:'running',witness:'12:345',service:'ready'}
const verified={...unknown(),system:'running',relay:'verified',generation:crypto.randomUUID()}
function clock() {
  let now=0
  const timers=new Map()
  return {now:()=>now,pending:()=>timers.size,
    setTimeout(fn,ms){timers.set(fn,now+ms);return fn},clearTimeout:fn=>timers.delete(fn),
    async tick(ms) {
      const end=now+ms
      for (let i=0;;i++) {
        const [fn,due]=[...timers].sort((a,b)=>a[1]-b[1])[0]??[]
        if (!fn || due>end) break
        assert.ok(i<100,'timer loop')
        now=due;timers.delete(fn);fn();await new Promise(resolve=>setImmediate(resolve))
      }
      now=end
    }}
}

test('a cached check schedules the remaining quota, not a second minute',async t=>{
  const c=clock(), probes=[]
  const m=monitor(mode=>{if (mode==='check') probes.push(c.now());return ready},c.now)
  const {generation}=await m.get('local',{target},signal)
  const first=await m.get('check',{target,generation},signal)
  await c.tick(checkInterval-1500)
  const row=watchRow((mode,s,g)=>m.get(mode,g?{target,generation:g}:{target},s),()=>{},c,c.now)
  t.after(row.stop);await row.start();await row.enable()
  await c.tick(1499)
  assert.deepEqual(probes,[0])
  await c.tick(1)
  assert.deepEqual(probes,[0,checkInterval])
  const cached=await m.get('check',{target,generation},signal)
  assert.notEqual(cached.evidence,first.evidence)
  assert.equal(cached.retryAfterMs,checkInterval)
})

test('missing or zero quota hint never creates a tight loop; invalid hints disarm',async ()=>{
  for (const hint of [undefined,0,-1,0.5,checkInterval+1,null]) {
    const c=clock(), checks=[]
    let armed
    const row=watchRow(mode=>{
      if (mode==='local') return verified
      checks.push(c.now());return hint===undefined?verified:{...verified,retryAfterMs:hint}
    },(_,__,enabled)=>{armed=enabled},c,c.now)
    await row.start();await row.enable()
    const valid=hint===undefined || hint===0
    assert.equal(armed,valid)
    await c.tick(checkInterval)
    assert.deepEqual(checks,valid?[0,checkInterval]:[0])
    row.stop()
  }
})

test('only a running verified relay exposes service state; local sampling does not renew evidence',async ()=>{
  const c=clock()
  let sample=ready, calls=0
  const m=monitor(()=>{calls++;return sample},c.now)
  const local=()=>m.get('local',{target},signal)
  const {generation}=await local()
  const check=()=>m.get('check',{target,generation},signal)
  await assert.rejects(m.get('local',{target,generation},signal),/Invalid/)
  await assert.rejects(m.get('check',{target},signal),/Invalid/)
  await assert.rejects(m.get('local',{target:'other'},signal),/Invalid/)
  assert.equal((await local()).service,'unchecked')
  assert.equal(calls,1)
  for (const [service,label,tone] of [['ready','Ready','green'],['denied','Auth failed','red'],
    ['version','Version mismatch','red'],['unconfirmed','Inconclusive','muted'],['bad','Inconclusive','muted']]) {
    sample={...ready,service}
    const result=await check(), view=presentation(result)
    assert.equal(view.service,label);assert.equal(view.tone,tone)
    await c.tick(localInterval)
    const cached=await local()
    assert.equal(cached.evidence,result.evidence)
    assert.equal(cached.validForMs,freshness-localInterval)
    await c.tick(freshness-localInterval)
    assert.equal((await local()).service,'expired')
  }
  for (sample of [{system:'stopped'},null,{...ready,witness:'bad'}]) {
    await c.tick(localInterval)
    const v=await local()
    assert.equal(v.generation,null);assert.equal(v.evidence,null)
    assert.equal(presentation(v).canCheck,false)
  }
})

test('generation change clears evidence and consent; stale generation cannot trigger a check',async t=>{
  const c=clock()
  let sample=ready, checks=0, armed, state
  const m=monitor(mode=>{if (mode==='check') checks++;return sample},c.now)
  const row=watchRow((mode,s,g)=>m.get(mode,g?{target,generation:g}:{target},s),
    (v,_,enabled)=>{state=v;armed=enabled},c,c.now)
  t.after(row.stop);await row.start()
  assert.equal(checks,0)
  const generation=state.generation
  await row.enable();assert.equal(state.service,'ready')
  sample={...ready,witness:'12:346'}
  await c.tick(localInterval)
  assert.notEqual(state.generation,generation);assert.equal(state.service,'unchecked')
  assert.equal(state.evidence,null);assert.equal(armed,false)
  await c.tick(checkInterval)
  await m.get('check',{target,generation},signal)
  assert.equal(checks,1)
  await row.enable();assert.equal(checks,2)
})

test('cached success cannot arm a row or extend its deadline, even during a hung renewal',async ()=>{
  const c=clock(), pending=Promise.withResolvers()
  const cached={...verified,service:'ready',evidence:crypto.randomUUID(),validForMs:freshness}
  let state, armed, checks=0, requestSignal
  const row=watchRow((mode,s)=>{
    if (mode==='local') return cached
    checks++;requestSignal=s;return pending.promise
  },(v,_,enabled)=>{state=v;armed=enabled},c,c.now)
  await row.start();await c.tick(localInterval)
  assert.equal(armed,false);assert.equal(checks,0)
  const done=row.enable()
  await c.tick(freshness-localInterval)
  assert.equal(state.service,'expired')
  row.disable();assert.ok(requestSignal.aborted)
  pending.resolve({...cached,evidence:crypto.randomUUID()});await done
  assert.equal(state.service,'expired');assert.equal(armed,false)
  await c.tick(checkInterval);assert.equal(checks,1);assert.equal(state.service,'expired')
  row.stop();assert.equal(c.pending(),0)
})

test('stop aborts in-flight local requests and suppresses late updates and remounts',async ()=>{
  const c=clock(), pending=Promise.withResolvers()
  let updates=0, s
  const row=watchRow((_,signal)=>{s=signal;return pending.promise},()=>updates++,c,c.now)
  const done=row.start();row.stop();row.stop()
  assert.ok(s.aborted);pending.resolve(verified);await done
  await row.start();await row.enable()
  assert.equal(updates,1);assert.equal(c.pending(),0)
})

test('monitor owners share in-flight work; closing one waiter does not abort the other or reset quota',async ()=>{
  const source=crypto.randomUUID(), pending=Promise.withResolvers()
  let checks=0
  const sample=mode=>{if (mode==='local') return ready;checks++;return pending.promise}
  const a=acquireMonitor(sample,source), b=acquireMonitor(sample,source)
  const {generation}=await a.get('local',{target},signal)
  const check=m=>m.get('check',{target,generation},signal)
  const first=check(a), second=check(b)
  await a.close();await a.close();pending.resolve(ready)
  await assert.rejects(first,{name:'AbortError'})
  assert.equal((await second).service,'ready');assert.equal(checks,1)
  await b.close()
  const next=acquireMonitor(sample,source)
  try {
    const fresh=await next.get('local',{target},signal)
    assert.notEqual(fresh.generation,generation);assert.equal(fresh.evidence,null)
    const limited=await next.get('check',{target,generation:fresh.generation},signal)
    assert.ok(limited.retryAfterMs>0 && limited.retryAfterMs<=checkInterval)
    assert.equal(checks,1)
  } finally {await next.close()}
})
