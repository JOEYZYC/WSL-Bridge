/** @jsxImportSource @opentui/solid */
import {Plugin} from '@opencode/plugin/tui'
import {createMemo,createSignal,For,onCleanup,onMount,Show} from 'solid-js'
import {Status} from './rpc.ts'
import {targets,unknown,presentation} from './status.mjs'
import {watchRow} from './watch-ui.mjs'

function Target(props:{ctx:Plugin.Context; target:string; location:Plugin.Context['location']}) {
  const [open,setOpen]=createSignal(false), [busy,setBusy]=createSignal<'local'|'check'>(), [armed,setArmed]=createSignal(false)
  const [state,setState]=createSignal(unknown()), view=createMemo(()=>presentation(state()))
  const watcher=watchRow((mode:'local'|'check',signal:AbortSignal,generation?:string)=>{
    const api=props.ctx.client.rpc(Status), options={location:props.location,signal}, target=props.target
    if (mode==='local') return api.local({target},options)
    if (!generation) throw Error('Missing relay generation')
    return api.check({target,generation},options)
  },(v:ReturnType<typeof unknown>,mode:'local'|'check'|undefined,enabled:boolean)=>{setState(v);setBusy(mode);setArmed(enabled)})
  onMount(()=>{void watcher.start()});onCleanup(watcher.stop)

  const toggle=()=>{setOpen(s=>!s)}, canStart=()=>open() && view().canCheck && !busy() && !armed()
  const start=()=>{if (canStart()) void watcher.enable()}, stop=()=>watcher.disable()
  props.ctx.keymap.layer(()=>({commands:[
    {id:`wsl-sidebar.toggle.${props.target}`,title:`Toggle ${props.target} details`,group:'WSL Bridge',palette:true,run:toggle},
    {id:`wsl-sidebar.start.${props.target}`,title:`Monitor ${props.target} OpenCode every minute`,group:'WSL Bridge',palette:true,enabled:canStart,run:start},
    {id:`wsl-sidebar.stop.${props.target}`,title:`Stop monitoring ${props.target} OpenCode`,group:'WSL Bridge',palette:true,enabled:armed,run:stop},
  ]}))
  const theme=props.ctx.theme
  const color=()=>view().tone==='green'?theme.text.feedback.success.base:view().tone==='red'?theme.text.feedback.error.base:theme.text.muted
  return <box>
    <box flexDirection="row" gap={1} onMouseUp={toggle}>
      <text fg={color()}>•</text>
      <text fg={theme.text.base} flexGrow={1} minWidth={0} truncate wrapMode="none">{props.target}</text>
      <text fg={color()} flexShrink={0}>{view().summary}</text>
    </box>
    <Show when={open()}>
      <box paddingLeft={2}>
        <box flexDirection="row"><text flexGrow={1} fg={theme.text.muted}>System</text><text fg={theme.text.base}>{view().system}</text></box>
        <box flexDirection="row"><text flexGrow={1} fg={theme.text.muted}>Relay Port</text><text fg={theme.text.base}>{view().address}</text></box>
        <box flexDirection="row" onMouseUp={armed()?stop:canStart()?start:undefined}>
          <text flexGrow={1} fg={theme.text.muted}>OpenCode{armed()?' [Stop]':canStart()?' [Monitor]':''}</text>
          <text fg={theme.text.base}>{busy()==='check' && state().service==='unchecked'?'Checking…':view().service}</text>
        </box>
      </box>
    </Show>
  </box>
}

function Section(props:{ctx:Plugin.Context; sessionID:string}) {
  const [open,setOpen]=createSignal(true), toggle=()=>{setOpen(s=>!s)}
  props.ctx.keymap.layer(()=>({commands:[{id:'wsl-sidebar.section',title:'Toggle WSL Bridge section',group:'WSL Bridge',palette:true,run:toggle}]}))
  // The slot is unmounted when the sidebar leaves, but slot inputs themselves
  // are reactive. Never let a reused row carry consent to a different location.
  const binding=createMemo(()=>{
    const ctx=props.ctx, directory=ctx.data.session.get(props.sessionID)?.location.directory??ctx.location?.directory
    if (!props.sessionID || !directory) return null
    const workspaceID=ctx.location?.directory===directory?ctx.location.workspaceID:undefined
    return {session:props.sessionID,location:{directory,workspaceID}}
  },null,{equals:(a,b)=>a?.session===b?.session && a?.location.directory===b?.location.directory && a?.location.workspaceID===b?.location.workspaceID})
  return <box>
    <text fg={props.ctx.theme.text.base} onMouseUp={toggle}><b>{open()?'▼ WSL Bridge':'▶ WSL Bridge'}</b></text>
    <Show when={open()}><Show keyed when={binding()}>{bound=>
      <For each={targets}>{target=><Target ctx={props.ctx} target={target} location={bound.location}/>}</For>
    }</Show></Show>
  </box>
}

export default Plugin.define({id:'workstation.wsl-sidebar',setup(ctx) {
  return ctx.ui.slot({append:'sidebar.content',render:props=><Section ctx={ctx} sessionID={props.sessionID}/>})
}})
