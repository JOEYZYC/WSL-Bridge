import {open} from 'node:fs/promises'

export const projectID = id => typeof id==='string' && /^[a-z][a-z0-9-]{0,31}$/u.test(id)
// Match the connection Host grammar; only exact registered names are routed.
const distroPattern=/^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/u
const projectDirectory = path => typeof path==='string' && path.isWellFormed() && path.startsWith('/') &&
  !/[\\\p{Cc}\p{Zl}\p{Zp}]/u.test(path) && path.slice(1).split('/').every(part=>part && part!=='.' && part!=='..')
export const defaultTarget=Object.freeze({distroName:'Ubuntu-24_04',port:17861,directory:'/root'})
export const sameTarget = (a,b) => !!a && !!b && a.id===b.id && a.distroName===b.distroName && a.port===b.port && a.directory===b.directory

export function projectRegistry(rows) {
  if (!Array.isArray(rows) || rows.length>32) throw Error('ProjectUnavailable')
  const targets=new Map(), ports=new Map(), distros=new Map()
  for (const row of rows) {
    if (!Array.isArray(row) || row.length!==4) throw Error('ProjectUnavailable')
    const [id,distroName,port,directory]=row
    if (!projectID(id) || targets.has(id) || typeof distroName!=='string' || !distroPattern.test(distroName) ||
        !Number.isInteger(port) || port<1 || port>65535 || !projectDirectory(directory)) throw Error('ProjectUnavailable')
    const distroKey=distroName.toLowerCase(), prior=distros.get(distroKey)
    if (((port===defaultTarget.port || distroKey===defaultTarget.distroName.toLowerCase()) &&
          !(port===defaultTarget.port && distroName===defaultTarget.distroName)) ||
        (prior && (prior.distroName!==distroName || prior.port!==port)) ||
        (ports.has(port) && ports.get(port)!==distroName))
      throw Error('ProjectUnavailable')
    const target=Object.freeze({id,distroName,port,directory})
    targets.set(id,target); distros.set(distroKey,target); ports.set(port,distroName)
  }
  return targets
}

export async function projectTarget(id, signal) {
  signal?.throwIfAborted()
  const file=await open(new URL('./projects.json',import.meta.url),'r')
  try {
    if (!(await file.stat()).isFile()) throw Error('ProjectUnavailable')
    const buffer=Buffer.alloc(16385)
    let size=0
    while (size<buffer.length) {
      signal?.throwIfAborted()
      const {bytesRead}=await file.read(buffer,size,buffer.length-size,null)
      if (!bytesRead) break
      size+=bytesRead
    }
    if (!size || size===buffer.length) throw Error('ProjectUnavailable')
    signal?.throwIfAborted()
    return projectRegistry(JSON.parse(new TextDecoder('utf-8',{fatal:true,ignoreBOM:true}).decode(buffer.subarray(0,size)))).get(id)
  } finally { await file.close() }
}
