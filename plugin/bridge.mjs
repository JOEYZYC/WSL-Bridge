import {createHash} from 'node:crypto'
import {watcher, original} from './watch.mjs'

const ROLE = 'wsl-remote', ROOT = 'orchestrator'
const statuses = ['Succeeded','PendingQuestion','PendingPermission','PendingQuestionAndPermission','Denied','Aborted','Timeout','TransportError','InvalidInput','VersionMismatch','ProfileMismatch','ExistingTurn','InvalidReceipt','UnexpectedTranscript','TurnFailed','NoBoundedText']
statuses.push('Submitted','Running','AcceptedUnconfirmed','DispatchUnconfirmed','ScanLimit','ResponseTooLarge','NoConfirmedText','PromptRejected')
const keysOK = i => Object.keys(i).every(k=>['agent','description','prompt','sessionID'].includes(k)) &&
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

function readFrame(r) { return {key:r.key,text:r.text,title:r.title,mode:'read',proof:r.proof} }
function annotate(reply, note) {
  reply.content += ` · ${note}`; reply.output.output=reply.content; return reply
}

export async function install(ctx, send, time) {
  const watches=watcher(ctx,async (r,signal)=>finish(await send(readFrame(r),signal),r.key).output,time)
  // Reject extras before the stock decoder drops them.
  await ctx.tool.hook('execute.before', event => {
    if (event.tool==='subagent' && event.input?.agent===ROLE &&
        !keysOK(event.input)) fail()
  })
  await ctx.tool.transform(editor => editor.update('subagent', tool => {
    const native = tool.execute
    tool.output = outputSchema
    tool.description += '\nException: wsl-remote submits a Windows-to-WSL text task, not a local child. Submitted confirms acceptance only. Continue working; a plugin notice queues for the original parent and may wake it. Never re-send uncertain dispatches. With a confirmed receipt this parent may use this agent, sessionID=remoteSessionID, prompt="read-result" and a description. Read only; no replies or approvals. Automatic tracking is bounded; receipts expire after 24h or plugin reload.'
    tool.execute = async (input, call) => {
      if (input.agent !== ROLE) return native(input,call)
      if (process.platform!=='win32' || call.codemode || call.automation || call.agent!==ROOT ||
          typeof call.id!=='string' || !call.id || typeof call.sessionID!=='string' || !call.sessionID || typeof call.messageID!=='string' || !call.messageID || !keysOK(input)) fail()
      const lookup = 'sessionID' in input, receipt = lookup && watches.get(input.sessionID)
      if (lookup && (!receipt?.accepted || receipt.parent!==call.sessionID)) fail()
      const description=input.description
      if (typeof description!=='string' || !description.isWellFormed() || /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u.test(description)) fail()
      const label=description.trim().replace(/\s+/gu,' ')
      if (!label || Buffer.byteLength(label)>160) fail()
      const title=lookup ? receipt.title : label
      const text = lookup ? receipt.text : input.prompt
      if (typeof text!=='string' || !text.trim() || !text.isWellFormed() || Buffer.byteLength(text)>4096 ||
          /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]/u.test(text)) fail()
      const key = lookup ? receipt.key : identity(call), outer = call.signal
      const timer = AbortSignal.timeout(90000), active=AbortSignal.any([outer,watches.signal]), gate = AbortSignal.any([active,timer])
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
        const reply=finish(await send(readFrame(receipt),active),key)
        // Keep the length-delimited remote body intact; watch state is local metadata.
        return annotate(reply,receipt.state)
      }
      // Reserve BEFORE awaiting the pipe. Prevent simultaneous dispatch of the same
      // tool call or eviction of a task for which a receipt is about to arrive.
      const id='ses_'+key, slot=watches.reserve(id)
      let frame
      try { frame=await send({key,text,title},active) } catch { /* pipe outcome unknown */ }
      if (!frame || (frame.status==='Submitted' && (frame.accepted!==true || frame.remoteSessionID!==id)))
        frame={status:'DispatchUnconfirmed',remoteSessionID:id}
      const reply=finish(frame,key)
      if (reply.output.status!=='Submitted') return reply
      Object.assign(slot,{accepted:true,parent:call.sessionID,key,text,title,proof:proof(call)})
      const state=watches.start(slot)
      return annotate(reply,watches.signal.aborted ? 'plugin closed; receipt lost; do not resend.' : `${state}. Same-parent read-result available until reload/24h; do not resend.`)
    }
  }))
  return ()=>watches.close()
}
