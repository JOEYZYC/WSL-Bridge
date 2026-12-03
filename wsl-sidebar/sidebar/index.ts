import {Plugin} from '@opencode/plugin'
import {Status} from './rpc.ts'
import {acquireMonitor} from './status.mjs'
import {sample} from './worker.mjs'

export default Plugin.define({id:'workstation.wsl-sidebar',async setup(ctx) {
  const state=acquireMonitor(sample,new URL('.',import.meta.url).href)
  try {
    // Stock RPC authenticates the server client, not the input device. An
    // authorized client can invoke the same generation-bound check as an opted-in TUI.
    await ctx.rpc.register(Status,{
      local:(input,call)=>state.get('local',input,call.signal),
      check:(input,call)=>state.get('check',input,call.signal),
    })
  } catch (e) {await state.close();throw e}
  return ()=>state.close()
}})
