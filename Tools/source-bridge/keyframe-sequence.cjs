'use strict';

const {randomUUID,createHash}=require('node:crypto');
const invalid=reason=>({ok:false,reason});
// Preserve the author's seconds. Equality for hit tests follows the same
// signed tick conversion as Swift, not a fixed decimal or frame grid.
const position=t=>Math.sign(t)*Math.round(Math.abs(t)*254016000000);
const sameTime=(a,b)=>a===b || Number.isSafeInteger(position(a)) && position(a)===position(b);
const arithmetic=t=>Number(t.toPrecision(15));
const identifier=id=>typeof id==='string' && id.trim().length>0;
const batch=new Set(['batchMove','copy','delete','setEase']);

// Never widen an empty or partially parsed selection to a whole track.
function selectionIssue(payload) {
  const {action='upsert',keyframeId:id,keyframeIds:ids,keyframeIndex:index,time,deltaTime}=payload;
  if (id!==undefined && !identifier(id) || ids!==undefined && (!Array.isArray(ids) || !ids.length ||
      !ids.every(identifier) || new Set(ids).size!==ids.length) ||
      index!==undefined && (!Number.isSafeInteger(index) || index<0))
    return '关键帧目标为空、重复或格式无效';
  const fields=[id,ids,index].filter(v=>v!==undefined).length;
  if (fields>1 || fields && ['create','timeReverse'].includes(action) ||
      !batch.has(action) && ids?.length>1) return '该操作的关键帧目标不唯一或冲突';
  if (time!=null && !Number.isFinite(time) || action==='batchMove' && !Number.isFinite(deltaTime))
    return '关键帧时间或偏移无效';
  if (!fields && ['copy','move','batchMove'].includes(action)) return '需要指定要移动或复制的关键帧';
  if (action==='setEase' && !fields && time==null) return '需要选择要修改插值的关键帧';
  for (const side of ['in','out']) {
    const kind=payload[side+'Interp'], ease=payload[side+'Ease'];
    if (kind!=null && !['linear','bezier','hold'].includes(kind)) return '不支持的插值方式';
    if (ease!=null) {
      const handles=Array.isArray(ease)?ease:[ease];
      if (!handles.length || handles.some(h=>!Number.isFinite(h?.speed) || !Number.isFinite(h?.influence) ||
          h.influence<0 || h.influence>1)) return '曲线手柄的速度或影响范围无效';
    }
  }
  if (payload.bezierSpline!=null && (!Array.isArray(payload.bezierSpline) || payload.bezierSpline.length!==4 ||
      !payload.bezierSpline.every((n,i)=>Number.isFinite(n) && (i%2 || n>=0 && n<=1)))) return '无效的贝塞尔控制点';
  if (action==='setEase' && !['inInterp','outInterp','inEase','outEase','bezierSpline','easing'].some(k=>payload[k]!=null))
    return '需要明确要修改的曲线区间和插值';
  if (action==='setEase' && payload.easing!=null &&
      (typeof payload.easing!=='string' || /[;{}<>]/.test(payload.easing))) return '缓动需要单一的时间函数';
  return null;
}

function applyEase(key,payload) {
  for (const field of ['inInterp','outInterp','inEase','outEase']) if (payload[field]!=null) key[field]=payload[field];
}

function reverseJS(key) {
  const mirror=ease=>{
    if (!ease || typeof key.v!=='number') return ease;
    if (Array.isArray(ease)) return ease.map(mirror);
    return Number.isFinite(ease.speed) ? {...ease,speed:-ease.speed} : ease;
  };
  return {...key,inInterp:key.outInterp,outInterp:key.inInterp,inEase:mirror(key.outEase),outEase:mirror(key.inEase)};
}

// Each adapter passes the real ordered stops of one verified source track.
// A requested set either resolves completely or leaves every value untouched.
function editSequence(keys,payload,{min=0,max=Infinity,defaultEase='linear',javascript=false,window,retainJumps=false}={}) {
  const {action='upsert',keyframeIndex,keyframeId,keyframeIds=[],time,value}=payload;
  const ids=keyframeId ? [keyframeId] : keyframeIds;
  const explicit=keyframeIndex!=null || ids.length>0;
  const t=time??null;
  if (keys.some(k=>!Number.isFinite(k.t)) || t!=null && (t<min || t>max))
    return invalid('目标时间超出了该动画的源时间范围');
  const wanted=new Set(ids);
  const indices=[];
  if (action!=='create' && action!=='timeReverse') {
    for (const [i,k] of keys.entries()) {
      const include=keyframeIndex!=null ? (k.index??i)===keyframeIndex :
        wanted.size ? wanted.has(k.id) : t!=null ? sameTime(k.t,t) : action==='setEase';
      if (include) indices.push(i);
    }
  }
  if (explicit && (indices.length!==(ids.length || 1) || ids.some(id=>!indices.some(i=>keys[i].id===id))) ||
      indices.length>1 && (!batch.has(action) || !explicit && t!=null))
    return invalid('关键帧目标无效或不唯一，请刷新轨道后重试');

  let items=keys.map(k=>({...k}));
  const target=items[indices[0]];
  if (action==='create' || action==='upsert' && !target) {
    if (t==null || value==null) return invalid('创建关键帧需要时间和值');
    const key={t,v:value};
    if (javascript) {
      Object.assign(key,{id:'kf-'+randomUUID(),inInterp:'linear',outInterp:'linear'});
      applyEase(key,payload);
    }
    items.push(key);
  } else if (action==='timeReverse') {
    if (!keys.length) return invalid('没有可反转的关键帧');
    items=items.map((k,i)=>({
      ...(javascript ? reverseJS(k) : {...k,easing:i===0 ? defaultEase : reverseTimingFunction(keys[i-1].easing ?? defaultEase)}),
      t:arithmetic(keys[0].t+keys.at(-1).t-k.t)
    }));
  } else if (!target) {
    return invalid('未找到目标关键帧');
  } else if (['upsert','update','move'].includes(action)) {
    if (action==='move' && t==null) return invalid('移动关键帧需要目标时间');
    target.t=t ?? target.t;
    if (action!=='move') {
      if (value!=null) target.v=value;
      if (javascript) applyEase(target,payload);
    }
  } else if (action==='batchMove') {
    for (const i of indices) items[i].t=arithmetic(items[i].t+payload.deltaTime);
  } else if (action==='copy') {
    if (t==null) return invalid('复制关键帧需要目标时间');
    const first=Math.min(...indices.map(i=>keys[i].t));
    for (const i of indices) {
      const copy=javascript ? {id:'kf-'+randomUUID()} : {id:null,index:null};
      items.push({...keys[i],...copy,t:arithmetic(t+keys[i].t-first)});
    }
  } else if (action==='delete') {
    const removed=new Set(indices);
    items=items.filter((_,i)=>!removed.has(i));
  } else if (action==='setEase') {
    const incoming=payload.inEase!=null || payload.inInterp!=null;
    const outgoing=payload.outEase!=null || payload.outInterp!=null || !incoming;
    for (const i of indices) {
      const before=incoming && i>0 && items[i-1].t!==items[i].t;
      const after=outgoing && i+1<items.length && items[i+1].t!==items[i].t;
      if (!payload.adjacentPreset) {
        if (incoming && !before) return invalid('此关键帧没有可编辑的入段');
        if (outgoing && !after) return invalid('此关键帧没有可编辑的出段');
      }
      if (!before && !after) return invalid('此关键帧没有可编辑的区间');
      if (javascript) {
        if (before) applyEase(items[i],{inInterp:payload.inInterp,inEase:payload.inEase});
        if (after) applyEase(items[i],{outInterp:payload.outInterp,outEase:payload.outEase});
      } else {
        if (before) items[i-1].easing=timingFunctionFromPayload(payload,items[i-1],items[i],true);
        if (after) items[i].easing=timingFunctionFromPayload(payload,items[i],items[i+1],false);
      }
    }
  } else return invalid('不支持的关键帧操作: '+action);

  if (items.some(k=>!Number.isFinite(k.t) || k.t<min && !sameTime(k.t,min) || k.t>max && !sameTime(k.t,max)))
    return invalid('目标时间超出了该动画的源时间范围');
  if (window && items.some(k=>!(k.t>=window.start && k.t<window.end)))
    return invalid('关键帧时间超出了所选时间范围');
  // Return destinations in source time. Native indices may all change on
  // insertion, so the selection cannot be restored by reusing those indices.
  const selected=action==='delete' ? [] : action==='timeReverse' ? items :
    items.length>keys.length ? items.slice(keys.length) : indices.map(i=>items[i]);
  items.sort((a,b)=>a.t-b.t);
  // Web Animations allows a jump consisting of two stops at one offset.
  // Retain the original participants and order, never merge a moved key.
  if (items.some((k,i)=>i && sameTime(k.t,items[i-1].t) &&
      !(retainJumps && keys.some((old,j)=>j && old.id===k.id && old.t===k.t &&
        keys[j-1].id===items[i-1].id && keys[j-1].t===old.t))))
    return invalid('目标时间已存在关键帧');
  if (typeof payload.onSelection==='function') payload.onSelection(selected.map(k=>k.t));
  return {ok:true,items};
}

function cubicBezier(easing) {
  const match = /^cubic-bezier\(\s*([^)]+)\)$/i.exec(easing ?? '');
  const numbers = match?.[1].split(',').map(Number);
  return numbers?.length === 4 && numbers.every(Number.isFinite) ? numbers : null;
}

function inspectTimingFunction(easing) {
  const presets = { ease: [0.25, 0.1, 0.25, 1], 'ease-in': [0.42, 0, 1, 1], 'ease-out': [0, 0, 0.58, 1], 'ease-in-out': [0.42, 0, 0.58, 1] };
  const bezierSpline = cubicBezier(easing) ?? (Object.hasOwn(presets, easing) ? presets[easing] : null);
  return { outInterp: /^(?:steps\(|step-)/i.test(easing ?? '') ? 'hold' : bezierSpline ? 'bezier' : 'linear', bezierSpline };
}

function reverseTimingFunction(easing) {
  const { bezierSpline } = inspectTimingFunction(easing);
  if (bezierSpline) {
    const [x1, y1, x2, y2] = bezierSpline;
    return formatBezier([1 - x2, 1 - y2, 1 - x1, 1 - y1]);
  }
  const step = /^steps\(\s*(\d+)(?:\s*,\s*([\w-]+))?\s*\)$/i.exec(easing);
  const opposite = { start: 'end', end: 'start', 'jump-start': 'jump-end', 'jump-end': 'jump-start' };
  if (step) return 'steps(' + step[1] + ', ' + (opposite[step[2] ?? 'end'] ?? step[2]) + ')';
  if (easing === 'step-start') return 'step-end';
  if (easing === 'step-end') return 'step-start';
  return easing;
}

function formatBezier(spline) {
  return 'cubic-bezier(' + spline.map(n => Number(n.toFixed(6))).join(', ') + ')';
}

function valueRate(start,end,seconds) {
  const a=Number(start),b=Number(end);
  return Number.isFinite(b-a) && b!==a && seconds>0 ? (b-a)/seconds : 1;
}

function timingFunctionFromPayload(payload, key, next, incoming) {
  if (typeof payload.easing==='string' && payload.easing.trim()) return payload.easing.trim();
  const interp=incoming?payload.inInterp:payload.outInterp;
  if (interp==='hold') return 'steps(1, end)';
  if (interp==='linear') return 'linear';
  if (Array.isArray(payload.bezierSpline) && payload.bezierSpline.length===4 && payload.bezierSpline.every(Number.isFinite))
    return formatBezier(payload.bezierSpline);
  const input=incoming?payload.inEase:payload.outEase;
  const handle=Array.isArray(input)?input[0]:input;
  if (interp!=='bezier' && !handle) return 'linear';
  const influence=Math.min(1,Math.max(0,Number(handle?.influence??1/3)));
  const slope=Number(handle?.speed??0)/valueRate(key.v,next.v,next.t-key.t);
  const curve=inspectTimingFunction(key.easing).bezierSpline?.slice()??[1/3,1/3,2/3,2/3];
  if (incoming) curve.splice(2,2,1-influence,1-influence*slope);
  else curve.splice(0,2,influence,influence*slope);
  return formatBezier(curve);
}

// CSS and WAAPI easing is stored on the start of the interval in source
// order. When playback is reversed the other endpoint owns that interval.
// The operation is its own inverse, including the last unused timing value.
function reverseIntervals(keys) {
  return keys.map((key,i)=>({...key,easing:reverseTimingFunction(keys[i-1]?.easing??'linear')})).reverse()
    .map((key,i)=>i===keys.length-1 ? {...key,easing:keys.at(-1)?.easing??'linear'} : key);
}

function stableTrackId(permanentOrLayerId, instanceId, propertyKey) {
  const input = `${permanentOrLayerId}:${instanceId || permanentOrLayerId}:${propertyKey}`;
  return createHash('sha256').update(input).digest('hex');
}

module.exports={sameTime,stableTrackId,selectionIssue,valueRate,reverseIntervals,editSequence,inspectTimingFunction,formatBezier};
