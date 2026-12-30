import assert from 'node:assert/strict'
import test from 'node:test'
import {install} from '../plugin/bridge.mjs'
import {limits,watcher} from '../plugin/watch.mjs'
import {defaultTarget, projectRegistry, projectTarget} from '../plugin/projects.mjs'

const distro='Ubuntu-24_04', directory='/root/Zephyr'
const windowsDirectory='/mnt/g/_MyProject/示例 😀 workspace'
const row=['demo',distro,17861,directory]
const windowsRow=['windows',distro,17861,windowsDirectory]
const project=projectRegistry([row]).get('demo')
const parent='ses_parent'
const task={agent:'wsl-remote',description:'Fixture task',prompt:'hello'}
const inputFields=['agent','description','model','prompt','sessionID']
const field={annotate:options=>({...field,options})}
const struct=fields=>({fields,mapFields:fn=>struct(fn(fields))})
const time={now:()=>0,later:()=>0,cancel:()=>{}}

function watchClock() {
  let now=0
  const timers=new Map()
  return {now:()=>now,later:(f,ms)=>{timers.set(f,now+ms); return f},cancel:f=>timers.delete(f),pending:()=>timers.size,
    async tick(ms){
      now+=ms
      for (const [f,due] of [...timers]) if (due<=now) { timers.delete(f); f() }
      await new Promise(resolve=>setImmediate(resolve))
    }}
}

async function setup({supported=true,resolve,respond,clock=time,native=async input=>({native:input})}={}) {
  const frames=[], approvals=[], notices=[]
  let hook, current=project
  const fields=Object.fromEntries(inputFields.map(key=>[key,field]))
  const tool={input:supported?struct(fields):{fields:{...fields,unexpected:field}},description:'baseline',execute:native}
  const ctx={tool:{hook:async (_,fn)=>{hook=fn},transform:async fn=>fn({update:(name,fn)=>{assert.equal(name,'subagent');fn(tool)}})},
    session:{get:async ({sessionID})=>({id:sessionID,agent:'orchestrator'}),synthetic:async n=>{
      notices.push(n); return {id:n.id,sessionID:n.sessionID,type:'synthetic',payload:{text:n.text,description:n.description}}
    }},
    agent:{list:async ()=>({data:[]})},permission:{assert:async req=>approvals.push(req)}}
  const close=await install(ctx,async q=>{
    frames.push(q)
    const frame={status:q.mode==='read'?'Running':'Submitted',remoteSessionID:'ses_'+q.key,accepted:true}
    return respond ? respond(q,frame) : frame
  },clock,resolve ?? (async id=>current?.id===id?current:undefined))
  const call={id:'tool1',agent:'orchestrator',sessionID:parent,messageID:'msg_parent',signal:new AbortController().signal}
  const invoke=async (input,params={})=>{
    hook({tool:'subagent',info:tool,input})
    // Drop unadvertised keys as a stock Struct would, after the raw execute.before hook.
    return tool.execute(Object.fromEntries(Object.entries(input).filter(([key])=>Object.hasOwn(tool.input.fields,key))),{...call,...params})
  }
  return {tool,frames,approvals,notices,close,invoke,remap(value){current=value}}
}

const lookup=sessionID=>({...task,description:'Verify original',sessionID,prompt:'read-result'})

test('transformed validator accepts native passthrough and remote results, rejects mixed shapes',async t=>{
  const result={output:{sessionID:'ses_native',status:'running',output:'started'},content:'started'}
  const m=await setup({native:async ()=>result});t.after(m.close)
  const {validate}=m.tool.output['~standard']
  assert.equal(await m.invoke({agent:'explorer',prompt:'text'}),result)
  assert.equal(m.approvals.length,0);assert.equal(m.frames.length,0)
  const remote=(await m.invoke(task)).output
  for (const value of [result.output,remote]) assert.equal(validate(value).value,value)
  for (const value of [{...remote,sessionID:parent},{...remote,remoteSessionID:'bad'},{...result.output,status:'Submitted'},null])
    assert.ok(validate(value).issues.length)
})

for (const stage of ['parent','synthetic']) test(`two stalled ${stage} calls release workers without duplicate or late notices`,async t=>{
  const clock=watchClock(), gate=Promise.withResolvers(), signals=[], sent=[]
  async function pause(where,id,signal) {
    if (stage===where && id!=='third') {signals.push(signal);await gate.promise}
  }
  const ctx={session:{
    async get({sessionID:id},{signal}) {await pause('parent',id,signal);return {id,agent:'orchestrator'}},
    async synthetic(n,{signal}) {sent.push(n.sessionID);await pause('synthetic',n.sessionID,signal);return {...n,type:'synthetic',payload:n}},
  }}
  const w=watcher(ctx,async ()=>({status:'Succeeded',output:'done'}),clock);t.after(w.close)
  const receipts=['first','second','third'].map((parent,i)=>{
    const key=String(i).repeat(64), r=Object.assign(w.reserve('ses_'+key),{key,parent,accepted:true})
    w.start(r);return r
  })
  await clock.tick(limits.first);await clock.tick(limits.tick);await clock.tick(limits.tick)
  assert.equal(signals.length,2);assert.equal(receipts[2].state,'watch scheduled')
  await clock.tick(15000);await clock.tick(limits.tick)
  assert.ok(signals.every(s=>s.aborted));assert.equal(receipts[2].state,'notice admitted')
  gate.resolve();await clock.tick(30000)
  assert.deepEqual(sent,stage==='parent'?['third']:['first','second','third'])
  for (const r of receipts.slice(0,2)) assert.match(r.state,/unconfirmed/)
  assert.equal(clock.pending(),3)
})

for (const stage of ['resolve','send']) test(`manual read expires during ${stage} even with same-ID replacement`,async t=>{
  const clock=watchClock(), gate=Promise.withResolvers(), entered=Promise.withResolvers()
  let block=false
  async function pause(where) {
    if (block && stage===where) {block=false;entered.resolve();await gate.promise}
  }
  const m=await setup({clock,resolve:async ()=>{await pause('resolve');return project},respond:async (q,f)=>{
    if (!q.mode) return f
    await pause('send');return {...f,status:'Succeeded',text:'stale'}
  }});t.after(m.close)
  const input={...task,project:'demo'}, id=(await m.invoke(input)).output.remoteSessionID
  block=true
  const late=m.invoke(lookup(id));await entered.promise
  await clock.tick(limits.receiptTTL)
  assert.equal((await m.invoke(input)).output.remoteSessionID,id)
  gate.resolve();await assert.rejects(late,/not permitted/)
  assert.equal(m.frames.filter(q=>q.mode).length,stage==='resolve'?0:1)
  assert.equal((await m.invoke(lookup(id))).output.status,'Succeeded')
})

for (const stage of ['parent','read','synthetic']) test(`receipt expiry during ${stage} cancels watch even if ID is reused`,async t=>{
  const clock=watchClock(), gate=Promise.withResolvers(), key='a'.repeat(64), id='ses_'+key
  let pending, sent=0
  async function pause(where,signal) {
    if (where===stage) {pending=signal;await gate.promise} // SDK may ignore cancellation
  }
  const ctx={session:{
    async get(_,opts){await pause('parent',opts.signal);return {id:parent,agent:'orchestrator'}},
    async synthetic(n,opts){sent++;await pause('synthetic',opts.signal);return {...n,type:'synthetic',payload:n}},
  }}
  const w=watcher(ctx,async (_,signal)=>{await pause('read',signal);return {status:'Succeeded',output:'answer'}},clock)
  t.after(w.close)
  const r=Object.assign(w.reserve(id),{key,parent,accepted:true})
  await clock.tick(limits.receiptTTL-limits.first-1)
  w.start(r);await clock.tick(limits.first);assert.ok(pending)
  await clock.tick(1);const replacement=w.reserve(id)
  gate.resolve();await clock.tick(limits.tick)
  assert.equal(sent,stage==='synthetic'?1:0)
  assert.equal(pending.aborted,true);assert.equal(r.state,'receipt expired')
  assert.equal(w.get(id),replacement);assert.equal(clock.pending(),1)
})

test('uncertain project requires same parent, approval, original binding and proof; verified pending resumes once',async t=>{
  const clock=watchClock(), gate=Promise.withResolvers()
  const m=await setup({clock,respond:async (q,f)=>{
    if (!q.mode) return {status:'DispatchUnconfirmed',accepted:false}
    if (q.mode==='read') return f
    await gate.promise
    return {...f,status:'PendingPermission',verified:true}
  }});t.after(m.close)
  const input={...task,project:'demo'}, first=await m.invoke(input)
  assert.match(first.content,/do not resend.*read-result/)
  const read=lookup(first.output.remoteSessionID)
  await clock.tick(6000);assert.equal(m.frames.length,1)
  await assert.rejects(m.invoke(read,{sessionID:'other'}),/not permitted/)
  await assert.rejects(m.invoke({...read,project:'demo'}),/not permitted/)
  assert.equal(m.approvals.length,1)
  m.remap({...project,port:18000})
  const blocked=await m.invoke(read)
  assert.equal(blocked.output.status,'DispatchUnconfirmed');assert.doesNotMatch(blocked.content,/not sent/)
  assert.equal(m.frames.length,1);m.remap(project)
  const pending=m.invoke(read,{id:'verify1'})
  await new Promise(resolve=>setImmediate(resolve))
  assert.equal((await m.invoke(read,{id:'verify2'})).output.status,'DispatchUnconfirmed')
  assert.equal(m.approvals.length,4);assert.equal(m.frames.length,2)
  assert.deepEqual(m.frames[1],{...m.frames[0],mode:'verify',proof:JSON.stringify(['wsl-remote:v1',parent,'msg_parent','tool1'])})
  gate.resolve();assert.match((await pending).content,/verified; watch scheduled/)
  await clock.tick(3000);await clock.tick(1000)
  assert.deepEqual(m.frames.map(f=>f.mode),[undefined,'verify','read'])
  assert.equal((await m.invoke(read)).output.status,'Running')
  await assert.rejects(m.invoke(input),/already attempted/)
})

test('pipe loss and malformed submission retain context; verified terminal read does not notify twice',async t=>{
  for (const lost of [null,undefined,{status:'Submitted',accepted:false},{status:'DispatchUnconfirmed',remoteSessionID:'wrong'}]) {
    const clock=watchClock()
    const m=await setup({clock,respond:(q,f)=>{
      if (q.mode) return {...f,verified:true,status:'Succeeded',text:'answer'}
      if (lost===null) throw Error('pipe')
      return lost
    }});t.after(m.close)
    const {output}=await m.invoke(task)
    assert.equal(output.status,'DispatchUnconfirmed')
    const result=await m.invoke(lookup(output.remoteSessionID))
    assert.equal(result.output.status,'Succeeded');assert.match(result.content,/answer/)
    assert.equal(m.frames[1].mode,'verify');assert.equal(m.frames[1].text,task.prompt)
    await clock.tick(30000);assert.equal(m.frames.length,2);assert.equal(m.notices.length,0)
    await m.invoke(lookup(output.remoteSessionID));assert.equal(m.frames[2].mode,'read')
  }
})

test('no promotion from status alone, wrong ID, failed reads, rebinding during verification or late evidence',async t=>{
  const clock=watchClock(), gate=Promise.withResolvers()
  const replies=[{verified:false},{accepted:false},{remoteSessionID:'wrong'},{status:'Submitted'},
    {status:'ProfileMismatch'},{status:'Timeout'},{status:'ProjectUnavailable'},null]
  let remap=true
  const m=await setup({clock,respond:async (q,f)=>{
    if (!q.mode) return {status:'DispatchUnconfirmed'}
    const ok={...f,status:'Succeeded',text:'private',verified:true}
    if (replies.length) {
      const next=replies.shift();if (!next) throw Error('lost')
      return {...ok,...next}
    }
    if (remap) {m.remap(undefined);return ok}
    await gate.promise;return {...ok,status:'Running'}
  }});t.after(m.close)
  const read=lookup((await m.invoke({...task,project:'demo'})).output.remoteSessionID)
  for (let i=0;i<9;i++) {
    const r=await m.invoke(read)
    assert.equal(r.output.status,'DispatchUnconfirmed');assert.doesNotMatch(r.content,/private|not sent|watch scheduled/)
  }
  m.remap(project);remap=false
  const late=m.invoke(read);await new Promise(resolve=>setImmediate(resolve))
  await clock.tick(limits.receiptTTL);gate.resolve()
  assert.equal((await late).output.status,'DispatchUnconfirmed')
  assert.equal(clock.pending(),0);await assert.rejects(m.invoke(read),/not permitted/)
  assert.ok(m.frames.slice(1).every(f=>f.mode==='verify'))
})

test('unconfirmed slots expire on close and a bare ID cannot restore them',async ()=>{
  const m=await setup({respond:()=>({status:'DispatchUnconfirmed'})})
  const read=lookup((await m.invoke(task)).output.remoteSessionID);m.close()
  await assert.rejects(m.invoke(read),/not permitted/)
  const fresh=await setup();await assert.rejects(fresh.invoke(read),/not permitted/)
  assert.equal(fresh.frames.length,0);fresh.close()
})

test('confirmed pre-prompt failures release capacity, timer and same-call reservation',async t=>{
  const clock=watchClock()
  let failure={status:'ProjectOffline',accepted:false}
  const m=await setup({clock,respond:(_,frame)=>failure??frame}); t.after(m.close)
  const input={...task,project:'demo'}
  for (let i=0;i<=limits.receipts;i++) {
    assert.equal((await m.invoke(input,{id:String(i)})).output.status,'ProjectOffline')
    assert.equal(clock.pending(),0)
  }
  for (const status of ['ProjectUnavailable','ProjectCredentialUnavailable','VersionMismatch','InvalidInput','TransportError']) {
    failure={status,accepted:false}
    assert.equal((await m.invoke(input)).output.status,status)
  }
  failure={status:'ProfileMismatch',accepted:false,remoteSessionID:'ses_'+m.frames.at(-1).key}
  assert.equal((await m.invoke(input)).output.status,'ProfileMismatch')
  failure={status:'Aborted'}
  assert.equal((await m.invoke(input)).output.status,'Aborted')
  assert.equal(clock.pending(),0)
  failure=null
  assert.equal((await m.invoke(input)).output.status,'Submitted')
  await assert.rejects(m.invoke(input),/already attempted/)
})

test('unknown, malformed, conflicting or possibly accepted dispatches stay reserved',async t=>{
  const clock=watchClock()
  const failures=[undefined,{status:'DispatchUnconfirmed',accepted:false},{status:'PromptRejected',accepted:false},
    {status:'InvalidReceipt',accepted:false},{status:'Submitted',accepted:false},{status:'ProjectOffline',accepted:true},
    {status:'Timeout'},{status:'TransportError',accepted:false,remoteSessionID:'wrong'},{status:'unknown',accepted:false}]
  const m=await setup({clock,respond:()=>{if (!failures.length) throw Error('lost pipe');return failures.shift()}}); t.after(m.close)
  const total=failures.length+1
  for (let i=0;i<total;i++) {
    const call={id:String(i)}
    await m.invoke(task,call)
    await assert.rejects(m.invoke(task,call),/already attempted/)
    assert.equal(clock.pending(),i+1)
  }
  assert.equal(m.frames.length,total)
  await clock.tick(limits.receiptTTL)
  assert.equal(clock.pending(),0)
})

test('registry is empty by default and routes several directories per exact endpoint',async ()=>{
  assert.equal(await projectTarget('demo'),undefined)
  assert.deepEqual(defaultTarget,{distroName:distro,port:17861,directory:'/root'})
  assert.deepEqual(project,{id:'demo',distroName:distro,port:17861,directory})
  const routes=projectRegistry([row,windowsRow,['nested',distro,17861,directory+'/child'],['same',distro,17861,directory],
    ['another','Debian.Test-1',18123,'/root'],['last','Test',65535,'/foo'],['first','X',1,'/bar']])
  assert.equal(routes.size,7)
  assert.deepEqual(routes.get('windows'),{id:'windows',distroName:distro,port:17861,directory:windowsDirectory})
  assert.deepEqual(routes.get('another'),{id:'another',distroName:'Debian.Test-1',port:18123,directory:'/root'})
})

test('registry rejects invalid paths, names, ports and ambiguous endpoints',()=>{
  for (const bad of [null,{},[[...row,'extra']],[['demo',17861,directory]],[['Demo',...row.slice(1)]],
    [row,row],[['demo','Debian',17861,directory]],[['demo',distro,17862,directory]],[['demo','ubuntu-24_04',17861,directory]],
    [['demo','ubuntu-24_04',17862,directory]],
    [['a','Test',18000,directory],['b','test',18000,directory]],[['a','Test',18000,directory],['b','test',18001,directory]],
    [['a','Test',18000,directory],['b','Test',18001,directory]],[['a','Test',18000,directory],['b','Other',18000,directory]],
    ...[0,65536,17861.5,'17861',null].map(port=>[['demo',distro,port,directory]]),
    ...['','//root','/','root','/root/','/root//test','/root/.','/root/../test','/root\\test',
      '/root/\n','/root/\x00','/root/\u0085','/root/\u2028','/root/\u2029','/root/\ud800'].map(path=>[['demo',distro,17861,path]]),
    ...['-Distro','Distro Name','Débian','Distro\n','http://localhost'].map(name=>[['demo',name,18000,directory]])])
    assert.throws(()=>projectRegistry(bad),/ProjectUnavailable/)
})

test('stock-compatible optional field is exposed, text and local calls are unchanged',async t=>{
  const m=await setup({resolve:()=>{throw Error('must not read registry')}}); t.after(m.close)
  assert.deepEqual(Object.keys(m.tool.input.fields),[...inputFields,'project'])
  assert.match(m.tool.input.fields.project.options.description,/operator-configured/)
  assert.deepEqual(await m.invoke({agent:'explorer',prompt:'text',model:'p/m'}),{native:{agent:'explorer',prompt:'text',model:'p/m'}})
  const result=await m.invoke(task)
  assert.equal(result.output.status,'Submitted')
  assert.deepEqual(Object.keys(m.frames[0]).sort(),['key','text','title'])
  assert.equal(m.frames[0].text,task.prompt)
  assert.equal(m.frames[0].key,'30fa62869f0449993f3fb20442bee425536db5af5d0563d612a68f11f74fac78')
  await m.invoke({...task,sessionID:result.output.remoteSessionID,prompt:'read-result'},{id:'read'})
  assert.deepEqual(Object.keys(m.frames[1]).sort(),['key','mode','proof','text','title'])
  assert.equal(m.frames[1].text,task.prompt)
})

test('invalid/unknown projects fail before approval or dispatch without fallback',async t=>{
  const m=await setup(); t.after(m.close)
  for (const extra of [{project:'../demo'},{project:'demo\n'},{project:null},{target:project},{directory},{port:17861},{distroName:distro},
    {project:'demo',sessionID:'ses_'+'a'.repeat(64),prompt:'read-result'},{agent:'explorer',project:'demo'}])
    await assert.rejects(m.invoke({...task,...extra}),/not permitted/)
  const reply=await m.invoke({...task,project:'missing'})
  assert.equal(reply.output.status,'ProjectUnavailable')
  assert.match(reply.content,/Prompt was not sent.*registry/)
  assert.equal(m.frames.length,0)
  assert.equal(m.approvals.length,0)
})

test('invalid registry prevents any dispatch or approval, even after a valid matching row',async t=>{
  const resolve=id=>projectRegistry([row,['bad','Debian',17861,'/root']]).get(id)
  const m=await setup({resolve}); t.after(m.close)
  const reply=await m.invoke({...task,project:'demo'})
  assert.equal(reply.output.status,'ProjectUnavailable')
  assert.deepEqual(m.frames,[])
  assert.deepEqual(m.approvals,[])
})

test('a different native schema refuses explicit projects, not text or local',async t=>{
  const m=await setup({supported:false}); t.after(m.close)
  await assert.rejects(m.invoke({...task,project:'demo'}),/ProjectUnavailable/)
  assert.equal(m.frames.length,0)
  assert.equal((await m.invoke(task)).output.status,'Submitted')
  assert.deepEqual(await m.invoke({agent:'explorer',prompt:'text'}),{native:{agent:'explorer',prompt:'text'}})
})

test('project receipt keeps target and exact prefixed prompt, rejects remap before spawn',async t=>{
  const m=await setup(); t.after(m.close)
  const result=await m.invoke({...task,project:'demo'})
  assert.equal(result.output.status,'Submitted')
  assert.match(result.content,/project=demo · watch scheduled/)
  assert.ok(!result.content.includes(directory))
  assert.deepEqual(m.frames[0].target,project)
  assert.match(m.frames[0].text,/^Work in the selected WSL working directory\. Write to Windows only when the request explicitly designates a Windows output destination\./)
  assert.match(m.frames[0].text,/Export only requested files\. Do not delete Windows files\. Do not rename or overwrite Windows files outside the requested export scope\./)
  assert.match(m.frames[0].text,/Do not flash hardware from WSL; leave flashing and hardware tests to Windows\./)
  assert.equal(m.frames[0].text.split('\n\nTask:\n').length,2)
  assert.ok(m.frames[0].text.endsWith('\n\nTask:\n'+task.prompt))
  assert.deepEqual(m.approvals.map(({action,resources,save})=>({action,resources,save})),[{action:'subagent',resources:['wsl-remote'],save:[]}])
  const read={...task,prompt:'read-result',sessionID:result.output.remoteSessionID}
  await assert.rejects(m.invoke(read,{sessionID:'ses_another',id:'read'}),/not permitted/)
  assert.equal((await m.invoke(read,{id:'read'})).output.status,'Running')
  assert.equal(m.frames[1].target,m.frames[0].target)
  assert.equal(m.frames[1].text,m.frames[0].text)
  for (const changed of [{port:17863},{directory:'/root/zephyr'},{distroName:'Debian'},{id:'different'}]) {
    m.remap({...project,...changed})
    assert.equal((await m.invoke(read,{id:'read'})).output.status,'ProjectUnavailable')
  }
  assert.equal(m.frames.length,2)
})

test('second project on the same endpoint sends its own Windows-mounted cwd and prefix counts toward UTF-8 limit',async t=>{
  const registry=projectRegistry([row,windowsRow])
  let resolutions=0
  const m=await setup({resolve:id=>{resolutions++; return registry.get(id)}}); t.after(m.close)
  assert.equal((await m.invoke({...task,project:'demo'})).output.status,'Submitted')
  const remaining=4096-(Buffer.byteLength(m.frames[0].text)-Buffer.byteLength(task.prompt))
  const prompt='😀'.repeat(Math.floor(remaining/4))+'a'.repeat(remaining%4)
  for (const invalid of [prompt+'a',' \n\t','\u0000','\ud800'])
    await assert.rejects(m.invoke({...task,project:'windows',prompt:invalid},{id:'invalid-prompt'}),/not permitted/)
  assert.equal(resolutions,1)
  assert.equal(m.approvals.length,1)
  assert.equal(m.frames.length,1)
  const reply=await m.invoke({...task,project:'windows',prompt},{id:'edge'})
  assert.equal(reply.output.status,'Submitted')
  assert.equal(Buffer.byteLength(m.frames[1].text),4096)
  assert.deepEqual(m.frames[1].target,registry.get('windows'))
  const read=await m.invoke({...task,sessionID:reply.output.remoteSessionID,prompt:'read-result'},{id:'read-edge'})
  assert.equal(read.output.status,'Running')
  assert.equal(m.frames[2].text,m.frames[1].text)
})

test('new project diagnostics are static and do not assert non-delivery when dispatch is uncertain',async t=>{
  let status
  const m=await setup({respond:(_,frame)=>({...frame,status,accepted:false,text:directory})}); t.after(m.close)
  for (const [value,hint] of Object.entries({ProjectOffline:/not sent.*relay/,ProjectCredentialUnavailable:/not sent.*enrollment/,
    ProjectUnauthorized:/not sent.*HTTP 401/,ProjectForbidden:/not sent.*HTTP 403/,VersionMismatch:/not sent.*stable OpenCode 2\.x\.y/,
    ProfileMismatch:/not sent.*project profile/,DispatchUnconfirmed:/acceptance is unknown; do not resend/})) {
    status=value
    const reply=await m.invoke({...task,project:'demo'},{id:value})
    assert.equal(reply.output.status,value)
    assert.match(reply.content,hint)
    assert.ok(!reply.content.includes(directory))
    assert.ok(!reply.content.includes('watch scheduled'))
  }
})

test('contradictory project diagnostics preserve original context for verification',async t=>{
  for (const accepted of [true,undefined,'false']) {
    const m=await setup({respond:(q,f)=>q.mode?{...f,verified:true,status:'Running'}:{...f,status:'ProjectUnauthorized',accepted}});t.after(m.close)
    const reply=await m.invoke({...task,project:'demo'})
    assert.equal(reply.output.status,'DispatchUnconfirmed');assert.doesNotMatch(reply.content,/not sent/)
    assert.equal((await m.invoke(lookup(reply.output.remoteSessionID))).output.status,'Running')
    assert.equal(m.frames[1].mode,'verify');assert.equal(m.frames[1].text,m.frames[0].text)
    assert.deepEqual(m.frames[1].target,project)
  }
})

test('project watcher retries offline, then stops on a route remap and preserves manual same-parent read',async t=>{
  const clock=watchClock()
  let offline=true
  const m=await setup({clock,respond:(q,frame)=>q.mode==='read' && offline?{...frame,status:'ProjectOffline'}:frame}); t.after(m.close)
  const {output:{remoteSessionID}}=await m.invoke({...task,project:'demo'})
  await clock.tick(3000)
  assert.equal(m.frames.length,2)
  assert.equal(m.frames[1].text,m.frames[0].text)
  assert.equal(m.notices.length,0)
  m.remap({...project,port:17863})
  await clock.tick(3000)
  await clock.tick(30000)
  assert.equal(m.frames.length,2)
  assert.equal(m.notices.length,1)
  assert.equal(m.notices[0].sessionID,parent)
  assert.match(m.notices[0].description,/project tracking stopped/)
  assert.match(m.notices[0].text,/ProjectUnavailable.*original binding.*outcome unknown.*did not cancel.*same-parent read-result; do not resend/s)
  const read={...task,prompt:'read-result',sessionID:remoteSessionID}
  const reply=await m.invoke(read,{id:'read'})
  assert.equal(reply.output.status,'ProjectUnavailable')
  assert.match(reply.content,/Read blocked; remote outcome unknown.*project tracking stopped/)
  m.remap(project); offline=false
  assert.equal((await m.invoke(read,{id:'read'})).output.status,'Running')
  assert.deepEqual(m.frames.map(frame=>frame.mode),[undefined,'read','read'])
})

test('watcher stops on project auth and profile/version rejection, not text-mode mismatches',async t=>{
  for (const [status,projectMode] of [['ProjectCredentialUnavailable',true],['ProjectUnauthorized',true],
    ['ProjectForbidden',true],['ProfileMismatch',true],['VersionMismatch',true],['VersionMismatch',false]]) {
    const clock=watchClock()
    const m=await setup({clock,respond:(q,frame)=>q.mode==='read'?{...frame,status,text:directory}:frame}); t.after(m.close)
    await m.invoke(projectMode?{...task,project:'demo'}:task)
    await clock.tick(3000)
    await clock.tick(3000)
    assert.equal(m.frames.length,projectMode?2:3)
    assert.equal(m.notices.length,projectMode?1:0)
    if (projectMode) {
      assert.match(m.notices[0].description,/project tracking stopped/)
      assert.ok(m.notices[0].text.includes(status))
      assert.ok(!m.notices[0].text.includes(directory))
    }
  }
})
