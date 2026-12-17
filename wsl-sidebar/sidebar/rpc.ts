import {Rpc} from '@opencode/plugin/rpc'
import {targets,rpcID,systems,relays,services,freshness,checkInterval,validTarget,validCheck} from './status.mjs'

// Stock's object decoder may strip unknown keys. Check the original argument
// before that can turn an over-specified request into a legitimate probe.
const schema={type:'object',required:['target'],properties:{target:{enum:targets}},additionalProperties:false} as const
const input={'~standard':{version:1,vendor:'wsl-status',jsonSchema:{input:()=>schema,output:()=>schema},
  validate:(v:unknown)=>validTarget(v)?{value:v as {target:string}}:{issues:[{message:'Expected only the configured target'}]}}} as const
const bound={...schema,required:['target','generation'],properties:{...schema.properties,generation:{type:'string',format:'uuid'}}} as const
const check={'~standard':{version:1,vendor:'wsl-status',jsonSchema:{input:()=>bound,output:()=>bound},
  validate:(v:unknown)=>validCheck(v)?{value:v as {target:string;generation:string}}:{issues:[{message:'Expected a target and relay generation'}]}}} as const
const tag={anyOf:[{type:'string',format:'uuid'},{type:'null'}]} as const
const output={type:'object',required:['system','relay','service','generation','evidence','validForMs'],additionalProperties:false,
  properties:{system:{enum:systems},relay:{enum:relays},service:{enum:services},generation:tag,evidence:tag,validForMs:{type:'integer',minimum:0,maximum:freshness},
    retryAfterMs:{type:'integer',minimum:0,maximum:checkInterval}}} as const
export const Status=Rpc.define({id:rpcID,methods:{local:{input,output},check:{input:check,output}},events:{}})
