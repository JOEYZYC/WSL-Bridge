import {createHash} from 'node:crypto'
import {watcher, original, projectReadStops} from './watch.mjs'
import {defaultTarget, projectID, projectTarget, sameTarget} from './projects.mjs'

const ROLE = 'wsl-remote', ROOT = 'orchestrator'
const statuses = ['Succeeded','PendingQuestion','PendingPermission','PendingQuestionAndPermission','Denied','Aborted','Timeout','TransportError','InvalidInput','VersionMismatch','ProfileMismatch','ExistingTurn','InvalidReceipt','UnexpectedTranscript','TurnFailed','NoBoundedText']
statuses.push('Submitted','Running','AcceptedUnconfirmed','DispatchUnconfirmed','ScanLimit','ResponseTooLarge','NoConfirmedText','PromptRejected','ProjectUnavailable')
statuses.push('ProjectOffline','ProjectCredentialUnavailable','ProjectUnauthorized','ProjectForbidden')
const keysOK = i => Object.keys(i).every(k=>['agent','description','prompt','sessionID','project'].includes(k)) &&
  (!Object.hasOwn(i,'project') || (projectID(i.project) && !('sessionID' in i))) &&
  (!('sessionID' in i) || (typeof i.sessionID==='string' && /^ses_[a-f0-9]{64}$/u.test(i.sessionID) && i.prompt==='read-result'))
const fail = () => { throw Error('WSL dispatch not permitted') }
const object = (properties, required) => ({type:'object',properties,required,additionalProperties:false})
const str = {type:'string'}
const union = {anyOf:[
  object({sessionID:{type:'string',pattern:'^ses'},status:{const:'running'},output:str}, ['sessionID','status','output']),
  object({remoteSessionID:{type:'string',pattern:'^ses_[0-9a-f]{64}$'},status:{enum:statuses},output:str}, ['status','output']),
]}

// In 2.4.3 a plain JSON output schema checks JSON encodability only. The public
// Standard Schema interface both advertises the union and validates actual results.
const outputSchema = {'~standard':{version:1,vendor:'wsl-dialog',jsonSchema:{input:()=>union,output:()=>union},validate(value){
  if (value && typeof value.output==='string') {
    const keys=Object.keys(value)
    if (value.status==='running' && typeof value.sessionID==='string' && value.sessionID.startsWith('ses') && keys.length===3) return {value}
    if (statuses.includes(value.status) && keys.every(k=>['status','output','remoteSessionID'].includes(k)) &&
        (value.remoteSessionID===undefined || /^ses_[0-9a-f]{64}$/.test(value.remoteSessionID))) return {value}
  }
  return {issues:[{message:'Invalid subagent result shape'}]}
}}}

export function identity(call) {
  return createHash('sha256').update(proof(call)).digest('hex')
}

function proof(call) {
  return JSON.stringify(['wsl-remote:v1',call.sessionID,call.messageID,call.id])
}

function finish(r, key) {
  if (!r || !statuses.includes(r.status) || (r.remoteSessionID !== undefined && r.remoteSessionID !== 'ses_'+key) ||
      (r.status === 'Succeeded' && (!r.remoteSessionID || typeof r.text !== 'string' || !r.text.length || !r.text.isWellFormed())) ||
      ((['Submitted','Succeeded','TurnFailed','NoConfirmedText','NoBoundedText','Running','AcceptedUnconfirmed'].includes(r.status) || r.status.startsWith('Pending')) &&
        (r.accepted!==true || !r.remoteSessionID))) r = {status:'TransportError'}
  if (r.status==='Succeeded' && (Buffer.byteLength(r.text)>16384 || r.text.split('\n').length>1000)) r={status:'NoBoundedText',remoteSessionID:r.remoteSessionID}
  // Length delimits the reply even if the remote text itself contains a boundary line.
  const prefix = `WSL ${r.status}${r.remoteSessionID ? ' · remoteSessionID='+r.remoteSessionID : ''}`
  const output = r.status==='Succeeded' ? `${prefix} · ${Buffer.byteLength(r.text)} UTF-8 bytes\n--- BEGIN WSL TEXT ---\n${r.text}\n--- END WSL TEXT ---` : prefix
  return {output:{status:r.status,...(r.remoteSessionID && {remoteSessionID:r.remoteSessionID}),output},content:output}
}

function readFrame(r) { return {key:r.key,text:r.text,title:r.title,mode:r.accepted?'read':'verify',proof:r.proof,...(r.target.id && {target:r.target})} }
function uncertain(key) {
  return annotate(finish({status:'DispatchUnconfirmed',remoteSessionID:'ses_'+key},key),
    'Prompt acceptance is unknown; do not resend. Original parent only: use sessionID=remoteSessionID, prompt="read-result" to verify (GET only, until reload/24h).')
}
// dispatch.ps1 maps every uncertain prompt attempt to DispatchUnconfirmed.
// A create attempt may have a session ID even before the prompt. A 409
// PromptRejected, on the other hand, may refer to an existing prompt.
function notSent(frame,id) {
  if (frame.status==='Aborted') return frame.accepted===undefined && frame.remoteSessionID===undefined // before spawn
  return frame.accepted===false && (frame.remoteSessionID===undefined || frame.remoteSessionID===id) &&
    (Object.hasOwn(projectReadStops,frame.status) || ['ProjectOffline','InvalidInput','ExistingTurn','UnexpectedTranscript',
      'Timeout','TransportError','ResponseTooLarge'].includes(frame.status))
}
function annotate(reply, note) {
  reply.content += ` · ${note}`; reply.output.output=reply.content; return reply
}

function finishProject(r,key,reading) {
  const reply=finish(r,key), {status}=reply.output
  const advice=Object.hasOwn(projectReadStops,status) ? projectReadStops[status] :
    status==='ProjectOffline' ? 'Check that the configured WSL distro, Windows relay, and OpenCode are running.' : ''
  if (advice) return annotate(reply,`${reading?'Read blocked; remote outcome unknown.':'Prompt was not sent.'} ${advice}`)
  return reply
}

const projectDescription='wsl-remote only, new calls only. Select an operator-configured project ID, not a path. Omit for text-only mode; an unavailable project never falls back to text mode.'
// Workflow convention, not a permission boundary. Preserve this exact wire text for reads.
const projectPrompt='Work in the selected WSL working directory. Write to Windows only when the request explicitly designates a Windows output destination. '+
  'Export only requested files. Do not delete Windows files. Do not rename or overwrite Windows files outside the requested export scope. '+
  'Do not flash hardware from WSL; leave flashing and hardware tests to Windows. Respect native OpenCode permissions.\n\nTask:\n'

export async function install(ctx, send, time, resolveProject=projectTarget) {
  const project = async (id,signal) => { try { return await resolveProject(id,signal) } catch { return undefined } }
  const read = async (r,signal) => {
    if (r.target.id && !sameTarget(r.target,await project(r.target.id,signal)))
      return {status:signal.aborted?'Aborted':'ProjectUnavailable',remoteSessionID:'ses_'+r.key}
    if (signal.aborted || watches.get('ses_'+r.key)!==r) return
    return send(readFrame(r),signal)
  }
  const watches=watcher(ctx,async (r,signal)=>finish(await read(r,signal),r.key).output,time)
  async function verify(r,signal) {
    const id='ses_'+r.key
    if (r.checking) return uncertain(r.key)
    r.checking=true
    try {
      const frame=await read(r,signal)
      if (frame?.verified!==true || frame.accepted!==true || frame.remoteSessionID!==id) return uncertain(r.key)
      const reply=finish(frame,r.key), status=reply.output.status
      const terminal=['Succeeded','TurnFailed','NoConfirmedText','NoBoundedText'].includes(status)
      if (!terminal && !status.startsWith('Pending') && !['Running','AcceptedUnconfirmed'].includes(status)) return uncertain(r.key)
      if (r.target.id && !sameTarget(r.target,await project(r.target.id,signal))) return uncertain(r.key)
      if (signal.aborted || watches.get(id)!==r) return uncertain(r.key)
      r.accepted=true
      if (terminal) r.state='terminal result read; no watch scheduled'
      else watches.start(r)
      return annotate(reply,'Original task verified; '+r.state)
    } catch { return uncertain(r.key) }
    finally { r.checking=false }
  }
  const installedInputs=new WeakSet()
  // Reject extras before the stock decoder drops them.
  await ctx.tool.hook('execute.before', event => {
    if (event.tool!=='subagent' || !event.input) return
    if (Object.hasOwn(event.input,'project')) {
      if (event.input.agent!==ROLE || !keysOK(event.input)) fail()
      // Do not let an unsupported/changed tool decoder silently turn a project call into text mode.
      if (!event.info?.input || !installedInputs.has(event.info.input)) throw Error('WSL ProjectUnavailable: project input schema unavailable')
    }
    if (event.input.agent===ROLE && !keysOK(event.input)) fail()
  })
  await ctx.tool.transform(editor => editor.update('subagent', tool => {
    const native = tool.execute
    const fields=tool.input?.fields
    if (typeof tool.input?.mapFields==='function' && fields && Object.keys(fields).sort().join(',')==='agent,description,model,prompt,sessionID') {
      try {
        // The pinned stock model field is optional String. Reuse its native validator,
        // replacing its annotation, without resolving Effect from the plugin directory.
        const revised=tool.input.mapFields(base=>({...base,project:base.model.annotate({description:projectDescription})}),{unsafePreserveChecks:true})
        if (!revised.fields?.project || revised===tool.input) throw Error('Unsupported tool schema')
        tool.input=revised
        installedInputs.add(revised)
      } catch { /* leave the stock schema installed; the raw hook refuses project calls */ }
    }
    tool.output = outputSchema
    tool.description += '\nException: wsl-remote submits a Windows-to-WSL text task, not a local child. Submitted confirms acceptance only. Continue working; a plugin notice queues for the original parent and may wake it. Never re-send uncertain dispatches. For a receipt or a new DispatchUnconfirmed this parent may use this agent, sessionID=remoteSessionID, prompt="read-result" and a description. Read only; no replies or approvals. Automatic tracking is bounded; receipts expire after 24h or plugin reload. Old IDs without saved context cannot be recovered.'
    if (installedInputs.has(tool.input)) tool.description += '\n'+projectDescription
    const projectEnabled=installedInputs.has(tool.input)
    tool.execute = async (input, call) => {
      if (input.agent !== ROLE) {
        if (Object.hasOwn(input,'project')) fail()
        return native(input,call)
      }
      if (process.platform!=='win32' || call.codemode || call.automation || call.agent!==ROOT ||
          typeof call.id!=='string' || !call.id || typeof call.sessionID!=='string' || !call.sessionID || typeof call.messageID!=='string' || !call.messageID || !keysOK(input)) fail()
      const lookup = 'sessionID' in input, receipt = lookup && watches.get(input.sessionID)
      if (lookup && ((!receipt?.accepted && !receipt?.recoverable) || receipt.parent!==call.sessionID)) fail()
      const description=input.description
      if (typeof description!=='string' || !description.isWellFormed() || /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u.test(description)) fail()
      const label=description.trim().replace(/\s+/gu,' ')
      if (!label || Buffer.byteLength(label)>160) fail()
      const title=lookup ? receipt.title : label
      let text = lookup ? receipt.text : input.prompt
      if (typeof text!=='string' || !text.trim() || !text.isWellFormed() || Buffer.byteLength(text)>4096 ||
          /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]/u.test(text)) fail()
      const key = lookup ? receipt.key : identity(call), outer = call.signal
      const active=AbortSignal.any([outer,watches.signal])
      let target=lookup ? receipt.target : defaultTarget
      if (Object.hasOwn(input,'project')) {
        if (!projectEnabled) return annotate(finish({status:'ProjectUnavailable'},key),'Project input schema unavailable; prompt was not sent.')
        text=projectPrompt+text
        if (Buffer.byteLength(text)>4096) fail()
        target=await project(input.project,active)
        if (active.aborted) return finish({status:'Aborted'},key)
        if (!target || target.id!==input.project) return finishProject({status:'ProjectUnavailable'},key,false)
        target=Object.freeze({...target})
      }
      const timer = AbortSignal.timeout(90000), gate = AbortSignal.any([active,timer])
      const rootOnly = async () => {
        const parent = await ctx.session.get({sessionID:call.sessionID},{signal:gate})
        if (!original(parent,call.sessionID)) fail()
      }
      const approved = async () => {
        await rootOnly()
        // A native agent with this ID could run locally when the transform is absent.
        const {data:agents} = await ctx.agent.list({}, {signal:gate})
        if (!Array.isArray(agents) || agents.some(role=>role.id===ROLE)) fail()
        gate.throwIfAborted()
        await ctx.permission.assert({sessionID:call.sessionID,agent:call.agent,action:'subagent',resources:[ROLE],save:[],source:{type:'tool',id:call.id,messageID:call.messageID}})
        gate.throwIfAborted()
        await rootOnly(); gate.throwIfAborted(); return true
      }
      // Permission.assert has no cancellation parameter. A late answer cannot initiate a send:
      // only the winner of this race can reach send(), never the approval continuation itself.
      let interrupt
      try {
        const timed = new Promise(resolve=>{ interrupt=()=>resolve(false); gate.addEventListener('abort',interrupt,{once:true}); if(gate.aborted) interrupt() })
        const ok = await Promise.race([approved(),timed])
        if (gate.aborted || !ok) return finish({status:active.aborted?'Aborted':timer.aborted?'Timeout':'Denied'},key)
      } finally { gate.removeEventListener('abort',interrupt) }
      if (lookup) {
        if (watches.get(input.sessionID)!==receipt) fail()
        if (!receipt.accepted) return verify(receipt,active)
        const frame=await read(receipt,active)
        if (watches.get(input.sessionID)!==receipt) fail()
        if (active.aborted) return finish({status:'Aborted'},key)
        const reply=receipt.target.id ? finishProject(frame,key,true) : finish(frame,key)
        // Keep the length-delimited remote body intact; watch state is local metadata.
        return annotate(reply,receipt.state)
      }
      // Reserve BEFORE awaiting the pipe. Prevent simultaneous dispatch of the same
      // tool call or eviction of a task for which a receipt is about to arrive.
      const id='ses_'+key, slot=watches.reserve(id)
      let frame
      try { frame=await send({key,text,title,...(target.id && {target})},active) } catch { /* pipe outcome unknown */ }
      const context={parent:call.sessionID,key,text,title,proof:proof(call),target}
      if (frame && notSent(frame,id)) {
        watches.release(id,slot)
        return target.id ? finishProject(frame,key,false) : finish(frame,key)
      }
      if (frame?.status==='PromptRejected' && frame.accepted===false && frame.remoteSessionID===id) return finish(frame,key)
      if (frame?.status!=='Submitted' || frame.accepted!==true || frame.remoteSessionID!==id) {
        Object.assign(slot,context,{recoverable:true})
        return uncertain(key)
      }
      const reply=finish(frame,key)
      Object.assign(slot,context,{accepted:true})
      const state=watches.start(slot)
      return annotate(reply,watches.signal.aborted ? 'plugin closed; receipt lost; do not resend.' : `${target.id ? `project=${target.id} · ` : ''}${state}. Same-parent read-result available until reload/24h; do not resend.`)
    }
  }))
  return ()=>watches.close()
}
