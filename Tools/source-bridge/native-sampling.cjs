'use strict';

const {inlineDeclarations}=require('./source-proof.cjs');

// Source stops describe one iteration. Only an observed active phase can map a
// playhead in a repeat or a globally eased Web Animation back to those stops.
function animationClock(timing,duration,delay) {
  const length = timing?.duration != null ? timing.duration / 1000 : duration;
  const begin = timing?.delay != null ? timing.delay / 1000 : delay;
  if (!(length > 0) || !Number.isFinite(length) || !Number.isFinite(begin)) return null;
  const reversed = ['reverse','alternate-reverse'].includes(timing?.direction);
  return {begin,length,reversed,editable:true,timing};
}

function timeAt(clock,offset) {
  return Number((clock.begin + clock.length*(clock.reversed ? 1-offset : offset)).toPrecision(15));
}
function offsetAt(clock,time) {
  const relative = (time-clock.begin)/clock.length;
  return Number((clock.reversed ? 1-relative : relative).toPrecision(15));
}

// Native effects own local time. The observed phase already includes WAAPI
// iterationStart, direction and overall easing. Never scale it again by rate.
function mapTime(clock,time) {
  if (!clock || !Number.isFinite(time) || !clock.editable) return;
  const {timing,begin,length}=clock;
  let offset,iteration=0;
  if (clock.smil) {
    const local=clock.observedAt===time && Number.isFinite(clock.currentTime) ? clock.currentTime : time;
    let elapsed=local-begin;
    if (elapsed < -1e-6) return;
    elapsed=Math.max(0,elapsed);
    const ended=elapsed>=clock.active;
    if (ended) {
      if (!clock.freeze && (clock.repeating || elapsed>clock.active+1e-6)) return;
      elapsed=clock.active;
    }
    const cycles=elapsed/length;
    iteration=ended ? Math.max(0,Math.ceil(cycles)-1) : Math.floor(cycles);
    offset=Math.min(1,cycles-iteration);
  } else {
    if (!timing || !Number.isFinite(timing.progress) || timing.progress<0 || timing.progress>1) return;
    if (!Number.isFinite(timing.localTime)) {
      if (Math.abs(offsetAt(clock,time)-timing.progress)>1e-6) return;
    } else if (clock.observedAt==null && Math.abs(timing.localTime-time*1000)>0.001 ||
               clock.observedAt!=null && Math.abs(clock.observedAt-time)>1e-6) return;
    iteration=timing.currentIteration??0;
    offset=timing.progress;
  }
  return {iteration,offset,time:timeAt(clock,offset)};
}

function atSourcePhase(payload,clock) {
  if (!['upsert','create'].includes(payload.action ?? 'upsert') || payload.keyframeId ||
      payload.keyframeIds?.length || payload.keyframeIndex!=null || !Number.isFinite(payload.time)) return payload;
  if (!clock?.smil && (!Number.isFinite(payload.frame?.time) || Math.abs(payload.time-payload.frame.time)>1e-6))
    return payload;
  // An ordinary finite interval may grow in either direction. Its frozen
  // value after the end is a sample, not a request to replace the final stop.
  if (clock?.smil && !clock.repeating) {
    const time=clock.observedAt===payload.time && Number.isFinite(clock.currentTime)
      ? clock.currentTime : payload.time;
    return clock.editable ? {...payload,time} : null;
  }
  const phase=mapTime(clock,payload.time);
  if (phase) return {...payload,time:phase.time};
  if (clock?.smil && clock.repeating || clock?.timing && Object.hasOwn(clock.timing,'progress'))
    return null;
  return payload;
}

function effectFor(node,key) {
  const effects=(node.runtimeAnimations ?? []).filter(effect=>effect.keyframes?.some(stop=>
    Object.keys(stop.properties ?? {}).some(name=>name.replace(/[A-Z]/g,c=>'-'+c.toLowerCase())===key)));
  if (effects.length!==1 || (effects[0].composite && effects[0].composite!=='replace') ||
      effects[0].keyframes.some(stop=>stop.composite && !['replace','auto'].includes(stop.composite))) return;
  return effects[0];
}

function replacesAtTime(track,node,files,time) {
  const key=track.propertyKey;
  if (key==='d' || (key.startsWith('transform') &&
      (key!=='transform' || node?.namespaceURI!=='http://www.w3.org/1999/xhtml'))) return false;
  if (track.mechanism==='svgSMIL') {
    const {file,start,end}=track.sourceLocation;
    const source=files[file].slice(start,end);
    if (time<track.begin || /\b(?:additive|accumulate)\s*=\s*['"]sum['"]/i.test(source)) return false;
    return !!mapTime(track.clock,time);
  }
  if (!['cssKeyframes','waapi'].includes(track.mechanism)) return false;
  const effect=effectFor(node,key);
  const timing=effect?.computedTiming;
  if (!(timing?.duration>0) || !Number.isFinite(timing.progress) || !Number.isFinite(timing.delay)) return false;
  if (track.clock) return !!mapTime(track.clock,time);
  const offset=(time*1000-timing.delay)/timing.duration;
  const progress=['reverse','alternate-reverse'].includes(timing.direction) ? 1-offset : offset;
  return Math.abs(progress-timing.progress)<=1e-6;
}

function playheadSample(track,node,files,time) {
  const key=track.propertyKey;
  if (!node?.runtime || !Number.isFinite(time)) return;
  const value=node.computedStyles?.[key];
  if (track.mechanism==='jsKeyframes') {
    // The author's sampler can be nonlinear even when its stop records carry
    // no easing fields. A direct, whole attribute exposes its actual value.
    // Never feed a composed transform or the final composite back as a delta.
    const site=track.sequence?.site;
    if (!site || track.phase?.time!==time || track.additiveTransform) return;
    let raw=node.svgAttrs?.[key];
    if (site.inline || site.property==='style') {
      const decl=inlineDeclarations({raw:node.svgAttrs?.style??'',start:0}).get(key);
      raw=decl && !decl.duplicate ? decl.raw : undefined;
    }
    if (typeof raw==='string' && raw.trim()) return {time,value:raw,sourceTime:track.phase.sourceTime};
    return;
  }
  if (!value || !replacesAtTime(track,node,files,time)) return;
  // Keep authored CSS units. SVG numeric attributes take local user units.
  const raw=track.mechanism==='svgSMIL' && /^[-+0-9.eE]+px$/.test(value) &&
    track.keyframes.every(stop=>Number.isFinite(Number(stop.rawValue))) ? value.slice(0,-2) : value;
  return {time,value:raw,sourceTime:mapTime(track.clock,time)?.time ?? time};
}
module.exports={mapTime,animationClock,timeAt,offsetAt,atSourcePhase,replacesAtTime,playheadSample};
