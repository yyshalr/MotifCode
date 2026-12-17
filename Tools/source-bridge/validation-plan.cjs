'use strict';

const {blendStyles,appearanceFields:appearance,changedProperties}=require('./operation-planner.cjs');
const {replacesAtTime}=require('./native-sampling.cjs');
const {callable,fieldName,walkScript}=require('./runtime/engine/source-graph.cjs');
const {projectTransform,multiplyMatrix,invertMatrix}=require('./runtime/engine/transform-engine.cjs');

const creates=new Set(['layer.create','vector.createShape','vector.booleanOp','vector.importSVG','asset.importImage','asset.place']);
const matrix=value=>Array.isArray(value) && value.length===6 && value.every(Number.isFinite);

function transformed(node,delta) {
  const parent=node.svgParentMatrix, world=node.svgWorldMatrix;
  if (!matrix(parent) || !matrix(world) || !delta) return;
  try {
    const local=projectTransform({delta,parentWorldMatrix:parent,worldMatrix:world}).matrix;
    const target=multiplyMatrix(parent,multiplyMatrix(local,multiplyMatrix(invertMatrix(parent),world)));
    if (matrix(target)) return target;
  } catch {} // A missing or singular coordinate basis cannot prove a world-space result.
}

// A key's source value is not necessarily the rendered value. Only compare at the
// observed key time, on one replacing track. Additive transform keys retain a base.
function atPlayhead(command,frame) {
  const {action='upsert',propertyKey:key,evidence,keyframeId}=command;
  if (!['create','upsert','update'].includes(action) || !key || key.startsWith('transform') || key==='d') return false;
  const matches=track=>track.layerId===evidence.layerId && track.propertyKey===key;
  const tracks=frame.animations?.rawTracks?.filter(matches) ?? [];
  if (tracks.length>1 || frame.animations?.smilEffects?.filter(matches).length>1) return false;
  const track=tracks[0];
  const id=keyframeId ?? command.keyframeIds?.[0];
  const time=command.time ?? track?.keyframes?.find(k=>k.id===id)?.time;
  const playhead=id && track?.clock?.local ? track.phase?.sourceTime : frame.time;
  if (!Number.isFinite(time) || !Number.isFinite(playhead) || Math.abs(time-playhead)>1e-6) return false;
  if (!track) return !evidence.driven?.has(key) && evidence.binding?.canAnimate===true;
  if (command.mechanism && track.mechanism!==command.mechanism) return false;
  if (track.mechanism==='jsKeyframes') return evidence.binding?.canAnimate===true && !track.keyframes?.some(k=>k.muted);
  return replacesAtTime(track,evidence.node,evidence.files,time);
}

function expectedValues(method,command,frame) {
  const values={};
  function add(key,value) {
    if (typeof value!=='string' && !Number.isFinite(value)) return;
    const text=String(value).trim();
    if (!text || /^(inherit|initial|unset|currentColor|revert(?:-layer)?|auto)$/i.test(text) ||
        /\b(?:var|calc|min|max|clamp|env)\s*\(|\$\{|%/.test(text)) return;
    values[key]=text;
  }
  switch (method) {
    case 'edit.literal':
    case 'property.set':
      if (command.key==='mix-blend-mode') Object.assign(values,blendStyles(command.evidence.binding,command.value));
      else add(command.key,command.value);
      break;
    case 'property.editExpression': add(command.propertyKey,command.attributeValue); break;
    case 'layer.rename': add('data-label',command.newLabel); break;
    case 'layer.compositing':
      add('opacity',command.opacity);
      if (command.blendMode!=null) Object.assign(values,blendStyles(command.evidence.binding,command.blendMode));
      break;
    case 'vector.setAppearance':
      for (const [field,name] of Object.entries(appearance)) add(name,command.appearance[field]);
      break;
    case 'vector.replacePath': add('d',command.pathD); break;
    case 'animation.editKeyframe':
      if (atPlayhead(command,frame)) add(command.propertyKey,command.value);
      break;
  }
  return values;
}

function evidenceForHTMLTrack(command,frame) {
  const {action,propertyKey,evidence}=command;
  return evidence?.binding?.html && ['upsert','create'].includes(action ?? 'upsert') &&
    !frame.animations?.rawTracks?.some(track=>track.layerId===evidence.layerId && track.propertyKey===propertyKey);
}

function readback(method,command,frame,result) {
  if (result.threeChange || !Number.isFinite(frame?.time) || frame.time<0) return;
  const time=result.placementWindow?.start??frame.time;
  if (result.layerId && creates.has(method)) return {id:result.layerId,time};
  const node=command?.evidence?.node;
  if (!node?.runtime || frame.preview || frame.byId.get(node.id)!==node) return;
  const target={time,tag:method==='vector.replacePath'?'path':node.tag};
  if (node.namespaceURI==='http://www.w3.org/1999/xhtml') target.namespaceURI=node.namespaceURI;
  const path=node.elementPath;
  if (Array.isArray(path) && path.length && path.every(index=>Number.isSafeInteger(index) && index>=0))
    target.elementPath=path;
  if (typeof node.domId==='string' && node.domId && ![...frame.byId.values()].some(other=>other && other!==node && other.domId===node.domId))
    target.id=node.domId;
  // Element paths are a same-time observation only, never a target for a later mutation.
  if (!target.id && !target.elementPath) return;
  if (method==='edit.transform') {
    const world=transformed(node,command.delta);
    if (world) return {...target,worldMatrix:world};
    return;
  }
  const values=expectedValues(method,command,frame);
  if (method==='animation.editKeyframe' && evidenceForHTMLTrack(command,frame)) {
    target.effectProperty=command.propertyKey;
    target.effectTime=command.time ?? frame.time;
  }
  if (Object.keys(values).length) return {...target,values};
  if (target.effectProperty) return target;
}

const structure=new Set([...creates,'asset.configure','layer.delete','layer.duplicate','layer.group','layer.ungroup','layer.reorder']);
// The editor may change one effect on the owner. Preserve all other
// effects, including transform components on that same owner.
function motionChange(command,frame) {
  const {layerId,propertyKey,action='upsert',sourceLocation:loc,mechanism}=command;
  const matches=(frame?.animations?.rawTracks??[]).filter(t=>t.layerId===layerId && t.propertyKey===propertyKey &&
    (!mechanism || mechanism===t.mechanism) && (!loc || t.sourceLocation?.file===loc.file && t.sourceLocation.start===loc.start));
  const track=matches.length===1 ? matches[0] : undefined;
  const html=command.evidence?.binding?.html;
  const kind=track?.mechanism??(html?'waapi':/\.(svg|html?)$/i.test(command.evidence?.entry)?'svgSMIL':'jsKeyframes');
  const editableLength=kind==='svgSMIL' ? !track?.clock?.repeating : !!track?.standalone;
  const preserveMotion=!!track && kind==='jsKeyframes' && command.preserveMotion===true;
  return {property:propertyKey,kind,action,creating:!track,editableLength,preserveMotion,
    component:track?.smilType??(propertyKey==='transform' ? /^\s*(\w+)\(/.exec(String(command.value))?.[1] : undefined),
    name:track?.animationName,id:track?.effectId};
}

// Use the first parameter of a seconds-based renderer, including local
// offsets and scale. These guards supply additional comparisons only.
// They cannot establish ownership or authorize a broader patch.
function authorBoundaries(scripts) {
  const points=new Set(),seen=new Map();
  let remaining=96;
  function inspect(graph,{mod,node:fn}={},args=[[1,0]]) {
    if (!callable(fn) || remaining<=0) return;
    const inputs=new Map();
    for (const [i,p] of fn.params.entries()) {
      const b=p.type==='Identifier' && mod.lookup(p);
      if (b && !b.written && args[i]) inputs.set(b,args[i]);
    }
    if (![...inputs.values()].some(([rate])=>rate!==0)) return;
    if (!seen.has(fn)) seen.set(fn,new Set());
    const signature=JSON.stringify(args);
    if (seen.get(fn).has(signature)) return;
    seen.get(fn).add(signature);
    remaining--;
    const values=new Map();
    function affine(node) {
      if (!node || values.has(node)) return values.get(node);
      values.set(node,undefined);
      const result=reduce(node);
      values.set(node,result);
      return result;
    }
    function reduce(node) {
      if (node.type==='Literal' && Number.isFinite(node.value)) return [0,node.value];
      if (node.type==='Identifier') {
        const binding=mod.lookup(node);
        if (inputs.has(binding)) return inputs.get(binding);
        if (binding && !binding.written && !binding.ambiguous) return affine(binding.init);
      }
      if (node.type==='UnaryExpression' && ['+','-'].includes(node.operator))
        return affine(node.argument)?.map(v=>node.operator==='-'?-v:v);
      if (node.type!=='BinaryExpression') return;
      const a=affine(node.left),b=affine(node.right);
      if (!a || !b) return;
      if (node.operator==='+') return [a[0]+b[0],a[1]+b[1]];
      if (node.operator==='-') return [a[0]-b[0],a[1]-b[1]];
      if (node.operator==='*' && !(a[0] && b[0])) return [a[0]*b[1]+b[0]*a[1],a[1]*b[1]];
      if (node.operator==='/' && !b[0] && b[1]) return [a[0]/b[1],a[1]/b[1]];
    }
    walkScript(fn.body,n=>{
      if (n.type==='CallExpression' && remaining>0) {
        const params=n.arguments.map(affine);
        if (params.some(param=>param?.[0])) inspect(graph,graph.resolve(mod,n.callee),params);
      }
      if (n.type!=='BinaryExpression' || !/^(?:[<>]=?|[!=]==?)$/.test(n.operator)) return;
      const a=affine(n.left),b=affine(n.right);
      if (!a || !b || a[0]===b[0]) return;
      const t=(b[1]-a[1])/(a[0]-b[0]);
      if (Number.isFinite(t) && t>=0) points.add(t);
    });
  }
  for (const {graph,mod} of scripts??[]) {
    inspect(graph,graph.exported(mod.file,'frameSVG'));
    if (!/\b(?:__seek|seekTime|motionReview)\b/.test(mod.text)) continue;
    walkScript(mod.ast,n=>{
      if (n.type==='FunctionDeclaration' && n.id?.name==='__seek') inspect(graph,{mod,node:n});
      if (n.type==='AssignmentExpression') {
        const key=n.left.name??fieldName(n.left);
        if (key==='__seek' || key==='seekTime' || key==='seek' && fieldName(n.left.object??{})==='motionReview')
          inspect(graph,graph.resolve(mod,n.right));
      }
      if (n.type==='Property' && (fieldName(n)==='seekTime' || fieldName(n)==='seek' && /\bmotionReview\b/.test(mod.text)))
        inspect(graph,graph.resolve(mod,n.value));
    });
  }
  return [...points].sort((a,b)=>a-b);
}

function adjacentTime(t,up) {
  if (!Number.isFinite(t)) return t;
  if (t===0) return up ? Number.MIN_VALUE : -Number.MIN_VALUE;
  const bytes=new DataView(new ArrayBuffer(8));
  bytes.setFloat64(0,t);
  bytes.setBigUint64(0,bytes.getBigUint64(0)+((t>0)===up?1n:-1n));
  return bytes.getFloat64(0);
}

function boundaryTimes({start,end}) {
  if (!(start>=0 && end>start && Number.isFinite(end))) return [];
  return [adjacentTime(start,false),start,start+(end-start)/2,adjacentTime(end,false),end]
    .filter(t=>t>=0 && Number.isFinite(t));
}

function buildChecks({method,command={},frame,result,base,timing,edits=[],authorCues=[]}) {
  const checks=[],targets=[],times=new Set(),owners=new Set();
  const check=readback(method,command,frame,result);
  if (check) checks.push(check);
  const add=(node,references)=>{
    if (!node?.runtime || node.three || owners.has(node)) return;
    owners.add(node);
    const approvedUses=command.scope==='global' && references && !references.unknown
      ? references.edges?.map(item=>item.use).filter(Boolean) : undefined;
    targets.push({runtimeId:node.id,id:node.domId || undefined,path:node.elementPath,tag:node.tag,origin:node.origin,
      approvedUses,
      memberKey:node.svgAttrs?.[node.origin?.keyAttribute]});
  };
  const insert=creates.has(method) && method!=='vector.booleanOp';
  if (!insert) add(command.evidence?.node,command.evidence?.references);
  for (const consumer of command.consumers??[]) {
    if (consumer===command.evidence) continue;
    add(consumer.node,consumer.references);
    const additional=readback(method,{...command,evidence:consumer},frame,result);
    if (additional) checks.push(additional);
  }
  if (!insert) for (const item of command.structureTargets?.values()??[]) {
    if (item.layerId!==command.targetParentId) add(item.node);
  }
  if (!command.evidence?.references && (command.scope==='global' || command.scope==='generator')) {
    for (const id of result.scopeInfo?.affectedObjects??[]) add(frame?.byId.get(id));
  }
  const selection=command.structureTargets?.values().next().value;
  const scope=result.placementWindow ?? (command.scope!=='global' && (command.evidence?.binding?.window ?? command.sourceHint?.window ?? selection?.binding?.window));
  const clockPairs=[];
  if (result.threeChange) {
    for (const t of [0,frame.time,frame.time+0.01,frame.duration/2,frame.duration-1e-5,...(result.threeChange.times??[])])
      if (t<frame.duration) times.add(t);
  }
  if (timing) {
    times.add(frame.time);
    times.add(0);
    for (const {old,windows} of timing.changes) for (const window of [old,...windows])
      for (const t of boundaryTimes({start:window.start,end:Math.min(window.end,frame.duration)})) times.add(t);
    // A shifted clip can cover an entire short-lived sibling between its
    // normal probes. Check the simultaneous output there as well, including
    // collisions between IDs emitted by two halves of the same factory.
    for (const {windows} of timing.changes) for (const w of windows) {
      for (const peer of timing.placements??[]) {
        if (w.id===peer.id) continue;
        const a=Math.max(w.start,peer.start), b=Math.min(w.end,peer.end,frame.duration);
        if (a<b && a>w.start && b<w.end) times.add(a);
      }
    }
  }
  if (method==='timeline.reorderShots') {
    for (const scene of result.shots) {
      const old=authorCues.find(s=>s.id===scene.id);
      if (!old || scene.id===old.id && old.start===scene.start) continue;
      for (const fraction of [0,0.5,0.999]) {
        const time=scene.start+(scene.end-scene.start)*fraction;
        times.add(time);
        clockPairs.push({time,base:old.start+(old.end-old.start)*fraction});
      }
    }
  }
  const compare=Number.isFinite(frame?.time) && !frame.preview && (targets.length>0 || structure.has(method));
  if (compare) {
    times.add(0);
    times.add(frame.time);
    if (scope) for (const t of boundaryTimes(scope)) times.add(t);
    // Use nearby *boundaries*, including the inactive side. Cues may overlap.
    const hints=[...authorCues,...(frame.intervals??[])].flatMap(s=>[s.start,s.end]).filter(Number.isFinite);
    for (const t of [...new Set(hints)].sort((a,b)=>Math.abs(a-frame.time)-Math.abs(b-frame.time)).slice(0,4)) {
      times.add(t);
      if (t>0) times.add(adjacentTime(t,false));
    }
    if (!hints.length) for (const time of [0.5,1,2]) times.add(time);
    // Bound the extra seeks on large programs and probe narrow intervals
    // on both sides, including a potentially distinct equality branch.
    const edges=authorBoundaries(frame.references?.entryScripts);
    const nearby=[...edges.keys()].sort((a,b)=>Math.abs(edges[a]-frame.time)-Math.abs(edges[b]-frame.time));
    for (const i of nearby.slice(0,4)) {
      const t=edges[i];
      times.add(t);
      times.add(t-Math.min(0.001,(t-(edges[i-1]??0))/2));
      times.add(t+Math.min(0.001,((edges[i+1]??Infinity)-t)/2));
    }
    if (method==='animation.editKeyframe') {
      const tracks=frame.animations?.rawTracks?.filter(t=>t.layerId===command.layerId && t.propertyKey===command.propertyKey)??[];
      const picked=command.keyframeId || command.keyframeIds?.length || command.keyframeIndex!=null;
      if (Number.isFinite(command.time) && (!picked || !tracks.length)) times.add(command.time);
      for (const track of tracks) {
        const local=track.clock?.local;
        const global=t=>local ? local.origin+(t-local.offset)/local.rate : t;
        if (Number.isFinite(command.time) && picked) times.add(global(command.time));
        const stops=(track.keyframes??[]).map(k=>k.time).filter(Number.isFinite).sort((a,b)=>a-b);
        const at=track.phase?.sourceTime??frame.time;
        const left=stops.findLast(t=>t<at),right=stops.find(t=>t>at);
        const selected=[command.keyframeId,...command.keyframeIds??[]].filter(Boolean);
        for (const key of track.keyframes??[]) if (selected.includes(key.id)) times.add(global(key.time));
        for (const t of [stops[0],stops.at(-1),left,right]) if (t!=null) times.add(global(t));
        if (command.preserveMotion && track.mechanism==='jsKeyframes') {
          // An author's interpolation may restart a nonlinear easing when
          // the same sampled value is inserted. Check both adjacent intervals.
          for (const t of [left,right]) if (t!=null) times.add(frame.time+(t-at)/(2*(local?.rate??1)));
        }
      }
    }
  }
  // The base shares unchanged files and resource stamps. Only changed text
  // and removed pending data have to cross the process boundary twice.
  const originals=(compare || times.size || edits.length) ? Object.fromEntries(Object.keys(result.patchedFiles??{}).map(file=>[file,base.files[file]??""])) : {};
  const properties=changedProperties(method,command).filter(Boolean).map(key=>key.split('.')[0]);
  if (method==='edit.transform' && edits.some(edit=>edit.styleProperty==='translate')) properties[0]='translate';
  if (properties.includes('mix-blend-mode')) properties.push('isolation');
  const addedSources=Object.keys(originals).filter(file=>!Object.hasOwn(base.files,file));
  return {operation:method,checks,targets,properties,originals,addedSources,observedAt:frame?.time,timing,
    paintOrder:result.paintOrder,three:result.threeChange,
    motion:method==='animation.editKeyframe' && !result.threeChange ? motionChange(command,frame) : undefined,
    clockPairs,keepOriginals:!!command.keepOriginals,containerPath:insert ? command.evidence?.node?.elementPath : undefined,
    selectorClass:edits.find(e=>e.selectorClass)?.selectorClass,
    baseEpoch:base?.epoch,baseRevision:base?.revision,baseAssets:base?.assetPaths??[],
    structural:structure.has(method) && !result.threeChange,createdId:creates.has(method) && !result.threeChange?result.layerId:undefined,
    compareAt:[...times].filter(t=>Number.isFinite(t)&&t>=0).sort((a,b)=>a-b),
    window:scope ? {start:scope.start,end:scope.end} : undefined,
    ranges:edits.map(({file,start,end,before,after})=>({file,start,end,before,after}))};
}

module.exports={buildChecks,boundaryTimes,adjacentTime};
