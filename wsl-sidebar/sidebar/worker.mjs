import {spawn} from 'node:child_process'
import {fileURLToPath} from 'node:url'

const file=fileURLToPath(new URL('./status.ps1',import.meta.url))
const pwsh='D:/Dev/Utilities/PowerShell/7.6.6/pwsh.exe'
export function sample(mode,expected) {
  if (process.platform!=='win32' || !['local','check'].includes(mode)) return Promise.resolve(null)
  if (mode==='check' && (typeof expected!=='string' || !/^\d{1,10}:\d{1,19}$/.test(expected))) return Promise.resolve(null)
  const child=spawn(pwsh,['-NoLogo','-NoProfile','-NonInteractive','-File',file,mode,...(mode==='check'?[expected]:[])],{shell:false,windowsHide:true,stdio:['ignore','pipe','ignore']})
  // Last resort for a genuinely stuck helper. Normal WSL list already has a 5s
  // process watchdog (+1s to drain pipes); manual HTTP has a separate 4s deadline.
  return collect(child,mode==='check'?30000:20000)
}

// Keep the single-flight slot until the child actually closes, even on timeout.
export function collect(child,deadline) {
  return new Promise(resolve=>{
    let text='',failed=false
    const stop=()=>{failed=true;child.kill()}
    const timer=setTimeout(stop,deadline)
    child.stdout.setEncoding('utf8');child.stdout.on('data',s=>{if (!failed && (text+=s).length>512) stop()})
    child.on('error',()=>{failed=true})
    child.once('close',code=>{
      clearTimeout(timer)
      if (!failed && code===0) {try {return resolve(JSON.parse(text))} catch {}}
      resolve(null)
    })
  })
}
