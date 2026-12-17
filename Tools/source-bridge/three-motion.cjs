'use strict';

const {threeEvidence,seekFunction,exported,namespace}=require('./runtime/engine/three.cjs');
const {walkScript}=require('./runtime/engine/source-graph.cjs');
const {formula}=require('./placement-source.cjs');
const {sameTime,stableTrackId,editSequence,selectionIssue}=require('./keyframe-sequence.cjs');
const {source,property,normalize,patch,propertyWrites}=require('./three-edits.cjs');
const check=(ok,message)=>{if (!ok) throw Error(message);};
const near=(a,b)=>sameTime(a,b) || Math.abs(a-b)<=16*Number.EPSILON*Math.max(1,Math.abs(a),Math.abs(b));
const literal=n=>n?.type==='Literal' && Number.isFinite(n.value)?n.value:
  n?.type==='UnaryExpression' && n.operator==='-' && Number.isFinite(n.argument.value)?-n.argument.value:undefined;
const interpolations={2300:'hold',2301:'linear',2302:'bezier'};
const modes={hold:'Discrete',linear:'Linear',bezier:'Smooth'};
const keyFrom=name=>{
  const match=/^\.(position|rotation|scale)\[([xyz])\]$/.exec(name);
  return match?match[1]+'.'+match[2]:null;
};

// A playhead observation does not describe what a retained or exported
// AnimationAction might do on another frame. Require one explicit play,
// including the ordinary shorthand mixer.clipAction(clip).play().
function independentAction(mod,call) {
  const parent=node=>mod.parents.get(node);
  let receiver=call;
  if (parent(call)?.type==='VariableDeclarator') {
    const decl=parent(call);
    const binding=mod.lookup(decl.id);
    if (decl.id.type!=='Identifier' || binding?.kind!=='const' || exported(mod,binding) ||
        binding.uses.length!==1 || parent(parent(decl))!==mod.ast) return false;
    receiver=binding.uses[0];
  }
  const play=parent(receiver), invocation=parent(play);
  return play?.type==='MemberExpression' && !play.computed && play.property.name==='play' &&
    invocation?.type==='CallExpression' && invocation.callee===play && !invocation.arguments.length &&
    parent(invocation)?.type==='ExpressionStatement' && parent(parent(invocation))===mod.ast;
}

function interpolation(mod,module,expr) {
  if (!expr) return 2301;
  let name;
  if (expr.type==='Identifier') name=module.table.get(mod.lookup(expr)?.id);
  if (expr.type==='MemberExpression' && !expr.computed && expr.object.type==='Identifier') {
    const ns=mod.lookup(expr.object);
    if (ns?module.table.get(ns.id)==='*':expr.object.name==='THREE') name=expr.property.name;
  }
  return {InterpolateLinear:2301,InterpolateSmooth:2302,InterpolateDiscrete:2300}[name];
}

function clipProof(graph,record,mixer,effect,owner,time) {
  const clip=graph.records.get(effect.clip), mix=graph.records.get(mixer.source);
  check(record.site.kind==='NumberKeyframeTrack' && clip?.site.independent && mix?.site.independent &&
    record.site.independent && record.mod===mix.mod && clip.mod===mix.mod,'需要独立的数值轨道和混合器');
  const mod=record.mod, module=graph.modules.find(m=>m.mod===mod);
  const input=module.clocks.filter(c=>c.record===mix);
  const action=module.actions.filter(c=>c.record===mix && mod.lookup(c.call.arguments[0])===clip.binding);
  check(input.length===1 && input[0].method==='setTime' && mixer.method==='setTime' &&
    graph.program.sites[mixer.site]?.start===input[0].site.start && action.length===1 &&
    action[0].call.arguments.length===1 && mod.lookup(mix.node.arguments[0])?.init===graph.records.get(owner.source)?.node,
    '当前混合器或剪辑的时间来源不唯一');
  const target=graph.records.get(owner.source);
  check(target && ![target,record,clip,mix].some(r=>r.exported) && mix.binding.uses.length===2 &&
    independentAction(mod,action[0].call) && interpolation(mod,module,record.node.arguments[3])===effect.interp,
    '轨道、剪辑、插值或播放动作还有其他来源或使用点');
  propertyWrites(target,keyFrom(effect.name),module);
  const arg=input[0].call.arguments[0];
  const running=seekFunction(mod,arg);
  const statement=mod.parents.get(input[0].call);
  check(running && !running.time.written && statement?.type==='ExpressionStatement' &&
    mod.parents.get(statement)===running.fn.body,'混合器时钟在条件中求值或已重写');
  const clock=formula(mod,arg,running.time);
  check(clock && !clock.period && clock.rate>0 && mixer.scale===1 && effect.speed===1 && effect.weight===1 &&
    effect.mode===2201 && effect.blend===2500 && near((time-clock.origin)*clock.rate+clock.offset,mixer.time),
    '不改写累积、混合或未确认的播放时钟');
  const [name,times,values]=record.node.arguments;
  const length=literal(clip.node.arguments[1]), tracks=clip.node.arguments[2];
  check(name.value===effect.name && length>0 && length===effect.duration && tracks?.type==='ArrayExpression' &&
    tracks.elements.filter(n=>n?.type==='Identifier' && mod.lookup(n)===record.binding).length===1 &&
    clip.binding.uses.length===1 && record.binding.uses.length===1,'不能重写共享轨道或由停点隐式决定的循环时长');
  check(times?.type==='ArrayExpression' && values?.type==='ArrayExpression' && times.elements.length===effect.times.length &&
    times.elements.length>0 && values.elements.length===times.elements.length &&
    times.elements.every((n,i)=>literal(n)>=0 && literal(n)<=length && Math.fround(literal(n))===effect.times[i] &&
      (i===0 || effect.times[i]>effect.times[i-1])) &&
    values.elements.every((n,i)=>Math.fround(literal(n))===effect.values[i]),'时间或数值已由其他逻辑修改');
  const phase=((mixer.time%length)+length)%length;
  check(near(phase,effect.time),'循环相位与实际剪辑不一致');
  return {record,clock,length,times,values,clip,mix};
}

// For Three's native cubic interpolant the derivative is the mean of
// adjacent secants. A wrapped endpoint uses the neighbour from the other
// end with the *endpoint value*, even when the two endpoint values differ.
// Only translate observed settings, never author a per-key cubic handle.
function nativeEase(effect,i) {
  if (effect.interp!==2302 || effect.times.length<2 || effect.times.length!==effect.values.length) return;
  const {times:t,values:v}=effect, last=v.length-1;
  const slope=n=>(v[n+1]-v[n])/(t[n+1]-t[n]);
  let speed;
  if (i>0 && i<last) speed=(slope(i-1)+slope(i))/2;
  else if (i===0) {
    if (effect.endingStart===2400) speed=slope(0);
    if (effect.endingStart===2401) speed=0;
    if (effect.endingStart===2402) speed=(slope(0)+(v[0]-v[last-1])/(t[last]-t[last-1]))/2;
  } else {
    if (effect.endingEnd===2400) speed=slope(last-1);
    if (effect.endingEnd===2401) speed=slope(last-1)/2;
    if (effect.endingEnd===2402) speed=(slope(last-1)+(v[1]-v[last])/(t[1]-t[0]))/2;
  }
  return Number.isFinite(speed)?{speed,influence:1/3}:undefined;
}

function tracks(files,frame) {
  if (!frame || ![...frame.byId.values()].some(n=>n?.three?.mixers?.length)) return [];
  const graph=threeEvidence(files), found=[];
  for (const owner of frame.byId.values()) {
    if (!owner?.three || !owner.runtime || owner.three.warning) continue;
    for (const mixer of owner.three.mixers??[]) for (const effect of mixer.tracks) {
      const record=graph?.records.get(effect.source), key=keyFrom(effect.name), interp=interpolations[effect.interp];
      if (!record || !key || !interp || effect.times.length!==effect.values.length) continue;
      let proof,reason;
      try { proof=clipProof(graph,record,mixer,effect,owner.three,frame.time); }
      catch (error) { reason=error.message; }
      const editable=!!proof && !frame.preview && !owner.locked && frame.scope.kind==='instance';
      const phase={time:frame.time,sourceTime:effect.time};
      if (proof) Object.assign(phase,{rate:proof.clock.rate,period:proof.length});
      const id=stableTrackId(owner.permanentId,record.key,key);
      const track={
        id,anchor:record.key,mechanism:'threeKeyframes',layerId:owner.id,objectPermanentId:owner.permanentId,
        layerLabel:owner.three.symbol,propertyKey:key,valueType:'scalar',sourceLocation:record.site,
        duration:effect.duration,editable,phase,reason,playheadSample:{...phase,value:String(owner.three.values[key])},
        keyframes:effect.times.map((t,index)=>({
          id:stableTrackId(record.key,String(t),key),time:proof?literal(proof.times.elements[index]):t,
          numericValue:effect.values[index],rawValue:String(effect.values[index]),outInterp:interp,inInterp:interp,
          inEase:index>0?nativeEase(effect,index):undefined,
          outEase:index<effect.times.length-1?nativeEase(effect,index):undefined
        }))
      };
      Object.defineProperty(track,'native',{value:{proof,mixer,effect}});
      found.push(track);
    }
  }
  for (const track of found) if (found.some(peer=>peer!==track && (peer.anchor===track.anchor ||
      peer.layerId===track.layerId && peer.propertyKey===track.propertyKey))) {
    track.editable=false;
    track.reason='存在多个实际消费点，不能独立改写此剪辑';
  }
  return found;
}

function replaceSeries(record,array,next) {
  // Preserve all original gaps and comments. Replacing or moving one
  // stop never serializes the surrounding declaration or unrelated fields.
  const values=array.elements, edits=[];
  for (let i=0;i<Math.min(values.length,next.length);i++) {
    if (literal(values[i])!==next[i]) edits.push(patch(record,values[i],String(next[i])));
  }
  if (next.length>values.length) {
    const start=record.base+values.at(-1).end;
    edits.push({file:record.site.file,start,end:start,before:'',after:', '+next.slice(values.length).join(', ')});
  }
  if (next.length<values.length) {
    const tail={start:values[next.length-1].end,end:values.at(-1).end};
    const change=patch(record,tail,'');
    check(!/\/[/*]/.test(change.before),'删除会影响数组中的作者注释');
    edits.push(change);
  }
  return edits;
}

function animationResult(ctx,state,edits,motion,selectionTimes) {
  const {record,info}=state;
  const threeChange={key:ctx.propertyKey,value:0,sources:[record.key],scene:info.sceneSource,camera:!!info.camera,
    localClone:false,projection:false,lookAt:false,motion,
    times:motion.times.flatMap((t,i)=>[Math.fround(t),(t+(motion.times[i+1]??t))/2]).map(t=>motion.origin+(t-motion.offset)/motion.rate)};
  return {ok:true,label:'三维关键帧',layerId:ctx.layerId,edits,response:{threeChange,selectionTimes}};
}

// A hold takes its new value only at or after the native Float32 stop.
// Keep the author's seconds whenever the engine already rounds down.
function holdTime(time) {
  const native=new Float32Array([time]);
  if (native[0]<=time) return time;
  // Clip positions are nonnegative, so the previous bit pattern is the
  // closest representable position on the earlier side of the playhead.
  new Uint32Array(native.buffer)[0]--;
  return native[0];
}

function change(ctx,state,track) {
  const {proof,effect}=track.native;
  check(track.editable && proof,track.reason??'此轨道不能独立修改');
  const {record,clock,length,times,values}=proof;
  const {action='upsert',keyframeId,keyframeIds,propertyKey:key}=ctx;
  const explicit=keyframeId!=null || keyframeIds!=null || ctx.keyframeIndex!=null;
  const payload={...ctx};
  let interp=effect.interp, selectionTimes=[], edits=[], playheadValue;
  const keys=track.keyframes.map((k,i)=>({id:k.id,t:k.time,v:literal(values.elements[i])}));
  let items=keys;
  if (action==='setInterpolation') {
    const name=modes[ctx.outInterp];
    check(name && !explicit && !ctx.inEase && !ctx.outEase,'请选择整条原生轨道的插值');
    const space=namespace(record);
    check(space,'需要已绑定的 Three.js 命名空间');
    if (space.edit) edits.push(space.edit);
    const next=space.name+'.Interpolate'+name;
    const current=record.node.arguments[3];
    if (current) {
      // clipProof already matched this binding to the observed interpolation.
      edits.push(patch(record,current,next));
    } else {
      const start=record.base+values.end;
      edits.push({file:record.site.file,start,end:start,before:'',after:', '+next});
    }
    interp=Number(Object.keys(interpolations).find(i=>interpolations[i]===ctx.outInterp));
  } else {
    check(action!=='setEase' && !ctx.inEase && !ctx.outEase && !ctx.inInterp && !ctx.outInterp,
      'Three.js 原生插值作用于整条轨道，不能写成单个区间的手柄');
    check(!(ctx.preserveMotion && effect.interp===2302),'新增平滑停点会改变原有切线，请指定目标值');
    if (!explicit && ['create','upsert'].includes(action)) {
      check(ctx.time==null || near(ctx.time,ctx.frame.time),'请在已确认的播放头位置插入');
      // A long clip can contain several frames inside a relative epsilon.
      // Match author ticks or a presented Float32 stop. A different tick
      // that would collapse to the same float fails the ordering check below.
      const hit=keys.find((k,i)=>sameTime(k.t,effect.time) || sameTime(effect.times[i],effect.time));
      payload.time=hit?.t??effect.time;
      if (interp===2300) {
        if (!hit || Math.fround(hit.t)>effect.time) payload.time=holdTime(effect.time);
        check(!keys.some(k=>k!==hit && (sameTime(k.t,payload.time) || Math.fround(k.t)===Math.fround(payload.time))),
          '该时刻与相邻的原生停点无法区分');
        if (hit && action==='upsert') payload.keyframeId=hit.id;
        playheadValue=ctx.value!=null?Math.fround(normalize(key,ctx.value,state.info.values)):undefined;
      }
    }
    if (ctx.value!=null) payload.value=normalize(key,ctx.value,state.info.values);
    payload.onSelection=times=>{selectionTimes=times;};
    const edit=editSequence(keys,payload,{max:length});
    check(edit.ok,edit.reason);
    items=edit.items;
    check(items.length>0 && items.every((k,i)=>Number.isFinite(k.v) && (!i || Math.fround(k.t)>Math.fround(items[i-1].t))),
      '需要保留至少一个可区分的原生停点');
    edits.push(...replaceSeries(record,times,items.map(k=>k.t)),...replaceSeries(record,values,items.map(k=>k.v)));
  }
  return animationResult(ctx,state,edits,{source:record.key,interp,playheadValue,times:items.map(k=>k.t),
    values:items.map(k=>k.v),duration:length,origin:clock.origin,rate:clock.rate,offset:clock.offset},selectionTimes);
}

function create(ctx,state) {
  const {record,module,graph,info}=state, {mod}=record, {propertyKey:key}=ctx;
  const match=/^(position|scale|rotation)\.([xyz])$/.exec(key);
  check(match && ctx.newTrack && ['create','upsert'].includes(ctx.action) &&
    near(ctx.time,ctx.frame.time) && !ctx.keyframeId && !ctx.keyframeIds,'需要在当前对象上新建独立数值轨道');
  const first=property({...ctx,key,value:String(info.values[key])});
  check(first.ok,first.reason);
  const site=graph.program.sites[info.consumption];
  const call=module.consumers.find(c=>c.site.start===site.start);
  const seek=call && seekFunction(mod,call.call);
  const space=namespace(record);
  check(seek && seek.fn.type==='FunctionDeclaration' && mod.parents.get(seek.fn)===mod.ast &&
    space && mod.lookup(seek.fn,space.name)===space.binding &&
    seek.fn.start>record.node.end && mod.lookup(seek.fn,record.site.name)===record.binding,
    '需要可确认的作品时钟、模块命名空间和实际 render 调用');
  const duration=ctx.frame.duration, time=ctx.frame.time;
  check(time>=0 && time<duration && duration>0,'不能在循环终点创建与起点不同的停点');
  const v=normalize(key,ctx.value,info.values);
  const times=time>0?[0,time]:[0], values=time>0?[info.values[key],v]:[v];
  const stem=record.site.name+match[1][0].toUpperCase()+match[1].slice(1)+match[2].toUpperCase();
  const names=new Set();
  walkScript(mod.ast,n=>{ if (n.type==='Identifier') names.add(n.name); });
  let root=stem;
  while (['Track','Clip','Mixer'].some(s=>names.has(root+s))) root+='_';
  const base=space.name;
  const start=record.base+seek.fn.start, body=seek.fn.body;
  const at=record.base+(body.body.find(n=>!n.directive)?.start??body.end-1);
  const declaration=`const ${root}Track = new ${base}.NumberKeyframeTrack(".${match[1]}[${match[2]}]", [${times.join(', ')}], [${values.join(', ')}], ${base}.InterpolateLinear);
const ${root}Clip = new ${base}.AnimationClip("${root}", ${duration}, [${root}Track]);
const ${root}Mixer = new ${base}.AnimationMixer(${record.site.name});
${root}Mixer.clipAction(${root}Clip).play();
`;
  const file=record.site.file;
  const edits=[{file,start,end:start,before:'',after:declaration},
    {file,start:at,end:at,before:'',after:root+'Mixer.setTime('+seek.time.id.name+');\n  '}];
  if (space.edit) edits.push(space.edit);
  return animationResult(ctx,state,edits,{newName:root+'Track',interp:2301,times,values,duration,origin:0,rate:1,offset:0},[time]);
}
function plan(ctx) {
  try {
    const issue=selectionIssue(ctx);
    check(!issue,issue);
    check((!ctx.scope || ctx.scope==='local') && (!ctx.mechanism || ctx.mechanism==='threeKeyframes'),'三维轨道的作用域或机制不符');
    const state=source(ctx);
    const list=tracks(ctx.files,ctx.frame).filter(t=>t.layerId===ctx.layerId && t.propertyKey===ctx.propertyKey);
    if (!list.length && !ctx.trackId) return create(ctx,state);
    const track=list.find(t=>t.id===ctx.trackId);
    check(track && !ctx.newTrack,'原生轨道与实际混合器或选择不符');
    return change(ctx,state,track);
  } catch (error) { return {ok:false,reason:error.message}; }
}
module.exports={tracks,plan};
