import {spawn} from 'node:child_process'
import {fileURLToPath} from 'node:url'

const pwsh = 'D:/Dev/Utilities/PowerShell/7.6.6/pwsh.exe'
const script = fileURLToPath(new URL('./dispatch.ps1', import.meta.url))

export function send(q, signal) {
  return new Promise(resolve => {
    if (signal.aborted) return resolve({status:'Aborted'})
    const child = spawn(pwsh, ['-NoLogo','-NoProfile','-NonInteractive','-File',script], {
      shell:false, windowsHide:true, stdio:['pipe','pipe','ignore'],
    })
    let chunks = [], size = 0, stopped
    const stop = status => { stopped ??= status; child.kill() }
    const abort = () => stop('Aborted')
    const timer = setTimeout(() => stop('Timeout'), 95000)
    signal.addEventListener('abort', abort, {once:true})
    child.stdout.on('data', chunk => {
      size += chunk.length
      if (size > 110000) return stop('TransportError')
      chunks.push(chunk)
    })
    child.on('error', () => { stopped ??= 'TransportError' })
    child.stdin.on('error', () => stop('TransportError'))
    child.once('close', code => {
      clearTimeout(timer); signal.removeEventListener('abort',abort)
      const candidate = {remoteSessionID:'ses_'+q.key}
      if (!stopped && code === 0) {
        try { return resolve(JSON.parse(new TextDecoder('utf-8',{fatal:true}).decode(Buffer.concat(chunks)))) } catch {}
      }
      // A local process/pipe failure does not prove remote cancellation or non-acceptance.
      resolve({status:q.mode==='read'?'AcceptedUnconfirmed':'DispatchUnconfirmed', accepted:q.mode==='read', ...candidate})
    })
    child.stdin.end(JSON.stringify(q),'utf8')
  })
}
