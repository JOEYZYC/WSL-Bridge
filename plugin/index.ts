import {Plugin} from '@opencode/plugin'
import {install} from './bridge.mjs'
import {send} from './spawn.mjs'
export default Plugin.define({id:'workstation.wsl-dialog', setup: ctx => install(ctx,send)})
