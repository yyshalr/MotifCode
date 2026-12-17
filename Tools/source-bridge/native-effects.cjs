'use strict';

// Property attribution and edits on native animation sources and user-authored overlays.

const layerOps = require('./layer-ops.cjs');
const {stableTrackId,editSequence,inspectTimingFunction,formatBezier,reverseIntervals} = require('./keyframe-sequence.cjs');
const {animationClock,timeAt,offsetAt,atSourcePhase} = require('./native-sampling.cjs');
const {htmlTarget,cssKey,waapiKey,effectHas,standaloneInterval,intervalEdits} = require('./html-animation.cjs');
const {supportsAnimationProperty,sourceLocation,lineColAt,inferValueType,jsMemberName,
  literalKeyframeValue,readAttrSpan,cssTransformActive} = require('./source-proof.cjs');
const {transformList}=require('./js-animation.cjs');
const {parse:parseCSS} = require('./runtime/node_modules/postcss');
const {parseMarkup,embedded} = require('./runtime/engine/source-syntax.cjs');
const {jsScripts,selectorQuery} = require('./runtime/engine/dom-bindings.cjs');
const { walkScript,sourceIndex } = require('./runtime/engine/source-graph.cjs');

const {
  escapeAttr,
  findElementClose,
  readOpeningTagAttributes,
  resolveElementSpan,
  detectIndent,
  upsertAttributeInOpeningTag
} = layerOps;

function parseSmilTimeSeconds(raw, fallback = 0) {
  if (raw == null) return fallback;
  const text = raw.trim();
  const units = /^([+-]?(?:\d+(?:\.\d*)?|\.\d+))(h|min|s|ms)?$/.exec(text);
  if (units) return Number(units[1]) * ({h:3600,min:60,s:1,ms:0.001}[units[2]] ?? 1);
  const clock = /^([+-]?)(?:(\d+):)?([0-5]\d):([0-5]\d(?:\.\d+)?)$/.exec(text);
  if (clock) return (clock[1] === '-' ? -1 : 1) *
    (3600*Number(clock[2] ?? 0) + 60*Number(clock[3]) + Number(clock[4]));
  return NaN;
}

function parseAttrMap(openTag) {
  return Object.fromEntries(readOpeningTagAttributes(openTag)
    .filter(attr => attr.valueStart != null)
    .map(attr => [attr.name, openTag.slice(attr.valueStart, attr.valueEnd)]));
}

function normalizeTrackPropertyKey(attrName, smilType) {
  if (attrName === 'transform' && smilType) {
    const t = String(smilType).toLowerCase();
    if (t === 'translate') return 'transform.translate';
    if (t === 'rotate') return 'transform.rotation';
    if (t === 'scale') return 'transform.scale';
  }
  return String(attrName || 'value');
}

// MARK: - Extractors for CSS @keyframes, SVG SMIL, WAAPI, JavaScript overlays, and <defs>

function extractDefsCatalog(files) {
  const gradients = [];
  const patterns = [];
  const filters = [];
  const clipPaths = [];
  const masks = [];
  const seen = new Set();

  const patternsSpec = [
    { re: /<(linearGradient|radialGradient)\b[^>]*\bid\s*=\s*["']([^"']+)["'][^>]*>/gi, list: gradients, kind: 'gradient' },
    { re: /<pattern\b[^>]*\bid\s*=\s*["']([^"']+)["'][^>]*>/gi, list: patterns, kind: 'pattern' },
    { re: /<filter\b[^>]*\bid\s*=\s*["']([^"']+)["'][^>]*>/gi, list: filters, kind: 'filter' },
    { re: /<clipPath\b[^>]*\bid\s*=\s*["']([^"']+)["'][^>]*>/gi, list: clipPaths, kind: 'clipPath' },
    { re: /<mask\b[^>]*\bid\s*=\s*["']([^"']+)["'][^>]*>/gi, list: masks, kind: 'mask' }
  ];

  for (const [file, src] of Object.entries(files || {})) {
    if (typeof src !== 'string') continue;
    for (const spec of patternsSpec) {
      spec.re.lastIndex = 0;
      let m;
      while ((m = spec.re.exec(src))) {
        const id = spec.kind === 'gradient' ? m[2] : m[1];
        const key = `${spec.kind}:${id}`;
        if (seen.has(key)) continue;
        seen.add(key);
        const lc = lineColAt(src, m.index);
        spec.list.push({ id, file, start: m.index, end: m.index + m[0].length, line: lc.line, col: lc.col });
      }
    }
  }
  return { gradients, patterns, filters, clipPaths, masks };
}

function parseSmilValues(attrs) {
  if (attrs.values) return decodeAttributeReferences(attrs.values).split(';').map(v => v.trim()).filter(Boolean);
  return [attrs.from, attrs.to].filter(v => v !== undefined).map(v => decodeAttributeReferences(v.trim()));
}

// Read only parsed SVG children. A literal in a script is considered only when
// this frame traced a real target back to precisely that literal and parent.
function smilElements(file,src,frame) {
  const elements = [];
  for (const owner of frame?.byId?.values() ?? []) {
    const origin=owner?.hint?.origin;
    if (origin?.file !== file || !origin.dom) continue;
    for (const {start,end} of origin.dom.animations) {
      const raw=src.slice(start,end);
      const tagName=raw.match(/^<(animate(?:Transform|Motion)?)\s/i)?.[1].toLowerCase();
      if (tagName) elements.push({fullStart:start,fullEnd:end,tagName,attrs:parseAttrMap(raw),parentId:owner.id});
    }
  }
  const visits = new Map();
  const owners = new Map();
  const document = /\.(?:html?|svg)$/i.test(file);
  if (document) visits.set(0,parseMarkup(file,src,()=>{}));
  else if (/\.m?js$/i.test(file)) {
    for (const node of frame?.byId?.values() ?? []) {
      const origin = node?.hint?.origin;
      if (origin?.file !== file || !Number.isInteger(origin.literalStart)) continue;
      if (!owners.has(origin.start)) owners.set(origin.start,[]);
      owners.get(origin.start).push(node);
      const base = origin.literalStart + 1 - '<svg>'.length;
      if (!visits.has(base)) {
        const fragment = src.slice(origin.literalStart+1,origin.literalEnd-1);
        visits.set(base,parseMarkup('fragment.html','<svg>'+fragment+'</svg>',()=>{}));
      }
    }
  }
  for (const [base,root] of visits) {
    function visit(node,parent) {
      const tagName = node.tagName?.toLowerCase();
      const loc = node.sourceCodeLocation?.startTag;
      if (loc && (!/\.html?$/i.test(file) || node.namespaceURI==='http://www.w3.org/2000/svg') &&
          ['animate','animatetransform','animatemotion','set'].includes(tagName)) {
        const fullStart = base+loc.startOffset, fullEnd = base+loc.endOffset;
        const attrs = parseAttrMap(src.slice(fullStart,fullEnd));
        const ref = attrs.href ?? attrs['xlink:href'];
        const entry = {fullStart,fullEnd,tagName,attrs,
          hasMotionPath:node.childNodes?.some(child=>child.tagName?.toLowerCase()==='mpath')};
        if (document) {
          const authored = Object.fromEntries((parent?.attrs ?? []).map(a=>[a.name,a.value]));
          const owners=!ref && frame?.animationOwners?.get(file+':'+fullStart);
          const target=ref ? /^#(.+)$/.exec(ref)?.[1] :
            authored['data-layer'] ?? authored['data-group'] ?? authored['data-motif-id'] ?? authored.id;
          for (const parentId of owners?.ids ?? [target]) {
            if (parentId && (!frame?.byId || frame.byId.get(parentId)))
              elements.push({...entry,parentId,shared:owners?.shared});
          }
        } else if (!ref) {
          const matches = owners.get(base+parent?.sourceCodeLocation?.startTag?.startOffset) ?? [];
          for (const owner of matches) {
            const shared = matches.length>1 || owner.hint.calls.length>0 || owner.hint.origin.inLoop;
            elements.push({...entry,parentId:owner.id,shared});
          }
        }
      }
      for (const child of node.childNodes ?? []) visit(child,node);
    }
    visit(root,null);
  }
  return elements;
}

// In a spline animation an uncurved interval is encoded as 0 0 1 1.
function smilCurve(s) {
  return s?.length === 4 && s.every(Number.isFinite) &&
    !(s[0] === 0 && s[1] === 0 && s[2] === 1 && s[3] === 1);
}

// A native motion path can override values. Only an explicit, additive sequence
// of unitless coordinate pairs has the same semantics as our translation stops.
function isTranslationSeries(attrs) {
  if (attrs.additive !== 'sum' || !['linear','discrete','spline'].includes(attrs.calcMode) ||
      attrs.path != null || attrs.keyPoints != null || attrs.rotate != null ||
      attrs.accumulate === 'sum' || !attrs.values) return false;
  const stops=attrs.values.split(';');
  if (!stops.every(pair=>smilTransform('transform.translate',pair)?.value.includes(' '))) return false;
  const unit=value=>value.trim() && Number(value)>=0 && Number(value)<=1;
  if (attrs.keyTimes!=null) {
    const times=attrs.keyTimes.split(';');
    if (times.length!==stops.length || Number(times[0])!==0 ||
        times.some((v,i)=>!unit(v) || (i>0 && Number(v)<=Number(times[i-1]))) ||
        (times.length>1 && attrs.calcMode!=='discrete' && Number(times.at(-1))!==1)) return false;
  }
  if (attrs.calcMode!=='spline') return true;
  const curves=attrs.keySplines?.split(';');
  return curves?.length===stops.length-1 && curves.every(curve=>{
    const controls=curve.trim().split(/[\s,]+/);
    return controls.length===4 && controls.every(unit);
  });
}

function smilClock(attrs,owner,tag,frame) {
  const begin=parseSmilTimeSeconds(attrs.begin,0), length=parseSmilTimeSeconds(attrs.dur,NaN);
  if (!Number.isFinite(begin) || !(length>0) || !Number.isFinite(length)) return;
  const limited=attrs.repeatDur && attrs.repeatDur!=='indefinite';
  const count=attrs.repeatCount==='indefinite' || attrs.repeatCount==null && attrs.repeatDur ?
    Infinity : Number(attrs.repeatCount??1);
  const repeatDur=limited ? parseSmilTimeSeconds(attrs.repeatDur,NaN) : Infinity;
  if (!(count>0) || !(repeatDur>0)) return;
  const active=Math.min(count*length,repeatDur);
  let measured;
  if (owner?.runtimeSMIL) {
    const candidates=owner.runtimeSMIL.filter(effect=>effect.tag===tag && [
      'id','attributeName','type','begin','dur','repeatCount','repeatDur','values','from','to','keyTimes','keySplines'
    ].every(key=>(effect.attributes[key]??'')===decodeAttributeReferences(attrs[key]??'')));
    if (candidates.length!==1) return;
    measured=candidates[0];
    if (measured.duration!=null && Math.abs(measured.duration-length)>.0001 ||
        measured.start!=null && Math.abs(measured.start-begin)>.0001) return;
  }
  return {begin,length,smil:true,repeating:!!attrs.repeatCount || !!attrs.repeatDur,
    freeze:attrs.fill==='freeze',active,currentTime:measured?.time,observedAt:frame?.time,
    editable:![attrs.end,attrs.min,attrs.max].some(Boolean)};
}

function extractSmilTracks(files,frame,effects=[]) {
  const tracks = [];
  for (const [file,src] of Object.entries(files ?? {})) {
    if (typeof src !== 'string' || !/<(?:animate(?:Transform|Motion)?|set)(?=[\s/>])/i.test(src)) continue;
    for (const {fullStart,fullEnd,tagName,attrs,parentId,shared,hasMotionPath} of smilElements(file,src,frame)) {
      const attrName = tagName === 'animatemotion' ? 'motionPath' : (attrs.attributeName || 'value');
      const translation = tagName === 'animatemotion' && !hasMotionPath && isTranslationSeries(attrs);
      const transformType = translation ? 'translate' : attrs.type;
      const additiveTransform = translation || (tagName === 'animatetransform' &&
        attrs.type === 'translate' && attrs.additive === 'sum');
      const propKey = additiveTransform ? 'transform' : normalizeTrackPropertyKey(attrName, attrs.type);
      const location = sourceLocation(file,src,fullStart,fullEnd);
      effects.push({layerId:parentId,propertyKey:propKey,sourceLocation:location});
      const clock=smilClock(attrs,frame?.byId?.get(parentId),tagName,frame);
      if (!clock) continue;
      const {begin,length:dur}=clock;
      const calcMode = (attrs.calcMode || (tagName === 'set' ? 'discrete' : 'linear')).toLowerCase();

      // Motion paths, paced timing and event starts have no explicit local stop times.
      const nativeValueSeries = tagName === 'animate' || tagName === 'animatetransform' || translation;
      if (!nativeValueSeries || !['linear','discrete','spline'].includes(calcMode)) continue;
      const rawValues = parseSmilValues(attrs);
      if (!rawValues.length || (!attrs.values && (attrs.from == null || attrs.to == null))) continue;

      let keyTimes = [];
      if (attrs.keyTimes) {
        keyTimes = attrs.keyTimes.split(';').map(v => parseFloat(v.trim())).filter(n => Number.isFinite(n));
      }
      if (attrs.keyTimes && keyTimes.length !== rawValues.length) continue;
      if (!attrs.keyTimes) {
        const intervals = calcMode === 'discrete' ? rawValues.length : rawValues.length - 1;
        keyTimes = rawValues.map((_, i) => intervals ? i / intervals : 0);
      }
      const keySplines = attrs.keySplines
        ? attrs.keySplines.split(';').map(s => s.trim().split(/[\s,]+/).map(Number).filter(Number.isFinite))
        : [];

      const curved = s => calcMode === 'spline' && smilCurve(s);
      const valueType = inferValueType(propKey, rawValues[0]);
      const keyframes = rawValues.map((val, i) => {
        const kt = keyTimes[i] ?? 0;
        const t = begin + kt * dur;
        const spline = keySplines[i];
        const isHold = calcMode === 'discrete' || tagName === 'set';
        const isBezier = curved(spline);
        const interp = isHold ? 'hold' : (isBezier ? 'bezier' : 'linear');
        return {
          id: `smil-${parentId}-${propKey}-${i}`,
          time: t,
          rawValue: additiveTransform ? transformType+'('+val+')' : val,
          valueType,
          inInterp: i > 0 ? (isHold ? 'hold' : (curved(keySplines[i - 1]) ? 'bezier' : 'linear')) : 'linear',
          outInterp: interp,
          bezierSpline: isBezier ? spline : null,
          sourceRef: { file, start: fullStart, end: fullEnd, smilIndex: i }
        };
      });

      tracks.push({
        id: stableTrackId(parentId, parentId, propKey),
        layerId: parentId,
        instanceId: parentId,
        layerLabel: parentId,
        propertyKey: propKey,
        displayName: `${parentId} · ${propKey}`,
        mechanism: 'svgSMIL',
        isRealKeyframeTrack: true,
        valueType,
        clock,editable: clock.editable && !rawValues.some(value => value.includes('${')),shared,
        duration: begin + dur,
        begin,
        repeatCount: attrs.repeatCount || '1',
        calcMode,
        smilTag: tagName,
        additiveTransform,
        smilType: transformType || null,
        keyframes,
        sourceLocation: location
      });
    }
  }
  return tracks;
}

// Authoritative offsets come from the CSS rule. Browser-computed keyframes can
// contain implicit endpoints, so observations bind owners and clocks only.
function cssSources(files) {
  const blocks = [];
  for (const [file,src] of Object.entries(files)) {
    if (typeof src !== 'string' || !/animation|keyframes/i.test(src)) continue;
    if (/\.css$/i.test(file)) blocks.push({file,start:0,text:src});
    else if (/\.(?:html?|svg)$/i.test(file) && /<style\b/i.test(src)) {
      function visit(node) {
        if (node.tagName === 'style' && node.sourceCodeLocation?.startTag &&
            !node.attrs?.some(a=>a.name==='media' && a.value.trim().toLowerCase()==='not all'))
          blocks.push({file,...embedded(node,src)});
        for (const child of node.childNodes ?? []) visit(child);
      }
      visit(parseMarkup(file,src,()=>{}));
    }
  }
  const declarations = [], definitions = [];
  for (const {file,start,text} of blocks) {
    let root;
    try { root = parseCSS(text,{from:undefined}); } catch { continue; }
    root.walkAtRules(/^(-webkit-)?keyframes$/i,rule=>definitions.push({file,start,rule,name:rule.params.trim()}));
    root.walkRules(rule=>{
      if (rule.parent !== root) return;
      const properties = Object.fromEntries(rule.nodes.filter(n=>n.type === 'decl').map(n=>[n.prop,n.value]));
      const token = properties['animation-name'] ?? properties.animation;
      if (!token) return;
      const times = properties.animation?.match(/(?:^|\s)[+-]?(?:\d+(?:\.\d*)?|\.\d+)m?s\b/g);
      const duration = parseSmilTimeSeconds(properties['animation-duration'] ?? times?.[0]);
      const delay = parseSmilTimeSeconds(properties['animation-delay'] ?? times?.[1]);
      for (const selector of rule.selectors) {
        const layerId = /^#([\w-]+)$/.exec(selector)?.[1] ?? /^\[data-layer=["']([^"']+)["']\]$/.exec(selector)?.[1];
        declarations.push({names:token.split(/[\s,]+/),layerId,duration,delay,selector});
      }
    });
  }
  return {definitions,declarations};
}

// Tracks are displayed in chronological order. Native timing functions live
// on source-order intervals, including when the effect plays backwards.
function timelineKeys(keys,clock) {
  const ordered=keys.slice().sort((a,b)=>a.offset-b.offset);
  return clock.reversed ? reverseIntervals(ordered) : ordered;
}

function displayedStops(keys,clock) {
  const ordered=timelineKeys(keys,clock);
  return ordered.map((k,i)=>({...k,...inspectTimingFunction(k.easing),
    inInterp:i?inspectTimingFunction(ordered[i-1].easing).outInterp:'linear'}));
}

function editEffect(keys,clock,payload) {
  const sorted=timelineKeys(keys,clock);
  const local=atSourcePhase(payload,clock);
  if (!local) return {ok:false,reason:'当前时刻没有有效的动画局部时间'};
  const result=editSequence(sorted,local,{min:clock.begin,max:clock.begin+clock.length,retainJumps:true});
  if (!result.ok) return result;
  if (clock.reversed) result.items=reverseIntervals(result.items);
  // Reversing twice should not reformat an untouched cubic, or replace an
  // inherited timing function with an explicitly serialized default.
  for (const item of result.items) {
    const prior=keys.find(k=>k.id===item.id);
    if (!prior || prior.easing===item.easing) continue;
    if (!['setEase','timeReverse'].includes(payload.action)) {
      item.easing=prior.easing;
      continue;
    }
    const a=inspectTimingFunction(prior.easing).bezierSpline;
    const b=inspectTimingFunction(item.easing).bezierSpline;
    if (a && b && a.every((v,i)=>Math.abs(v-b[i])<1e-7)) item.easing=prior.easing;
  }
  return result;
}

function extractCssKeyframeTracks(files,frame) {
  const {definitions,declarations} = cssSources(files);
  const tracks = [];
  for (const {file,start,rule,name} of definitions) {
    const uses = declarations.filter(d=>d.names.includes(name));
    const owners = [];
    for (const node of frame?.byId.values() ?? []) {
      for (const effect of node?.runtimeAnimations ?? []) {
        if (effect.kind !== 'CSSAnimation' || effect.name !== name || effect.playState==='idle') continue;
        const clock = animationClock(effect.computedTiming);
        if (clock) owners.push({layerId:node.id,clock:{...clock,observedAt:frame.time},effect});
      }
    }
    if (!frame && !owners.length) {
      for (const use of uses) {
        const clock = animationClock(null,use.duration,use.delay);
        if (clock && use.layerId)
          owners.push({layerId:use.layerId,clock});
      }
    }
    const from = start + rule.source.start.offset, end = start + rule.source.end.offset;
    const location = {file,start:from,end,...lineColAt(files[file],from)};
    const shared = owners.length > 1 || uses.length > 1;
    const consumers=frame?.references?.selectorOwners(uses.map(use=>use.selector));
    for (const {layerId,clock,effect} of owners) {
      const propMap = new Map(), offsets = new Set();
      let editable = clock.editable && rule.parent.type === 'root' && definitions.filter(d=>d.name===name).length === 1;
      for (const stop of rule.nodes ?? []) {
        if (stop.type === 'comment') continue;
        const offset = stop.type === 'rule' ? cssKeyframeOffset(stop.selector) : null;
        if (offset == null || offsets.has(offset)) { editable = false; continue; }
        offsets.add(offset);
        const sourceRef = {file,start:start+stop.source.start.offset,end:start+stop.source.end.offset,cssSelector:stop.selector};
        const timing = stop.nodes.findLast(d=>d.prop==='animation-timing-function')?.value ??
          effect?.keyframes?.find(k=>k.computedOffset===offset)?.easing;
        for (const decl of stop.nodes) {
          const property = decl.prop;
          if (decl.type !== 'decl' || property === 'animation-timing-function') continue;
          if (!propMap.has(property)) propMap.set(property,[]);
          const keys = propMap.get(property);
          if (keys.at(-1)?.offset === offset) editable = false;
          keys.push({id:'css-'+layerId+'-'+name+'-'+property+'-'+offset,time:timeAt(clock,offset),
            offset,rawValue:decl.value,easing:timing??'linear',sourceEasing:timing??'linear',sourceRef});
        }
      }
      for (const [propertyKey,keyframes] of propMap) {
        if (effect && (!effectHas(effect,propertyKey) ||
            effect.keyframes.some(k=>Number.isFinite(k.computedOffset) && k.computedOffset>0 && k.computedOffset<1 &&
              effectHas({keyframes:[k]},propertyKey) && !keyframes.some(stop=>Math.abs(stop.offset-k.computedOffset)<1e-6)))) continue;
        tracks.push({
          id:stableTrackId(layerId,layerId,propertyKey),animationName:name,layerId,instanceId:layerId,
          propertyKey,mechanism:'cssKeyframes',valueType:inferValueType(propertyKey,keyframes[0].rawValue),
          editable,shared,consumers,clock,duration:clock.begin+clock.length,keyframes:displayedStops(keyframes,clock),sourceLocation:location
        });
      }
    }
  }
  return tracks;
}

function staticObjectFields(node, normalize = key=>key) {
  if (node?.type !== 'ObjectExpression') return null;
  const properties = new Map();
  for (const p of node.properties) {
    if (p.type !== 'Property' || (p.computed && p.key.type !== 'Literal') || p.kind !== 'init' || p.method) return null;
    const raw = p.key.name ?? p.key.value;
    if (typeof raw !== 'string') return null;
    const name = normalize(raw);
    if (properties.has(name)) return null;
    properties.set(name, p);
  }
  return properties;
}

function waapiKeyframes(array) {
  const frames = array.elements.map((node, index) => {
    const fields = staticObjectFields(node,cssKey);
    const offset = fields?.get('offset')?.value;
    const easing = fields?.get('easing')?.value;
    return {
      node, index, fields,
      offset: typeof offset?.value === 'number' ? offset.value : null,
      easing: typeof easing?.value === 'string' ? easing.value : 'linear',
      editable: Boolean(fields) && (!offset || offset.value === null || typeof offset.value === 'number')
        && (!easing || typeof easing.value === 'string')
    };
  });
  if (frames.length) {
    frames.at(-1).offset ??= 1;
    frames[0].offset ??= 0;
    let left = 0;
    for (let right = 1; right < frames.length; right++) {
      if (frames[right].offset == null) continue;
      for (let i = left + 1; i < right; i++) {
        frames[i].offset = frames[left].offset + (frames[right].offset - frames[left].offset) * (i - left) / (right - left);
      }
      left = right;
    }
  }
  return frames;
}

// An effect must witness the authored offsets on the same element. Numeric
// values can be checked directly. CSS colors and lengths may be canonicalized
// by WebKit, so unknown equivalence never resolves a tie between declarations.
function matchesWAAPI(effect,frames,keys,duration,delay,options) {
  if (effect.kind!=='Animation' || effect.playState==='idle' || !keys.every(key=>effectHas(effect,key))) return false;
  const timing=effect.computedTiming;
  const id=literalKeyframeValue(options?.get('id')?.value);
  if (id!=null && String(id)!==effect.id ||
      Number.isFinite(duration) && !(Math.abs(timing?.duration-duration*1000)<1e-4) ||
      Number.isFinite(delay) && timing?.delay!=null && Math.abs(timing.delay-delay*1000)>1e-4) return false;
  for (const name of ['direction','iterations','iterationStart','endDelay']) {
    const value=literalKeyframeValue(options?.get(name)?.value);
    if (value!=null && timing?.[name]!=null && value!==timing[name]) return false;
  }
  if (effect.keyframes.length!==frames.length) return false;
  const taken=new Set();
  for (const row of frames) {
    if (!row.fields) return false;
    const candidate=effect.keyframes.find(stop=>{
      if (taken.has(stop) || stop.computedOffset!=null && Math.abs(stop.computedOffset-row.offset)>1e-6) return false;
      for (const key of keys) {
        const field=row.fields.get(key);
        if (!field) continue;
        const v=literalKeyframeValue(field.value);
        const actual=Object.entries(stop.properties??{}).find(([name])=>cssKey(name)===key)?.[1];
        if (actual==null && key!=='border-radius') return false;
        if (Number.isFinite(Number(v)) && Number.isFinite(Number(actual)) && Math.abs(Number(v)-Number(actual))>1e-6) return false;
      }
      return true;
    });
    if (!candidate) return false;
    taken.add(candidate);
  }
  return true;
}

function waapiOwner(query,files,frame,keys,duration,delay,interval,frames,options,site) {
  if (!query) return null;
  if (!frame) {
    const clock = animationClock(null,duration,delay);
    return query.id && clock ? {layerId:query.id,clock} : null;
  }
  const candidates = [];
  for (const node of frame.byId.values()) {
    if (!node || (query.tag && query.tag !== node.tag)) continue;
    if (query.dom && (node.hint?.file!==query.file || node.hint?.start!==query.start || !node.hint.origin?.dom)) continue;
    const hint = node.hint;
    const html=htmlTarget({node});
    const attrs = {...(hint ? (html && frame.html?.get(hint.start)?.attrs) || parseAttrMap(files[hint.file].slice(hint.start,hint.end)) : {}),...node.svgAttrs};
    if (query.id && query.id !== (node.domId ?? attrs.id ?? (html ? null : node.id))) continue;
    if (query.className && !attrs.class?.split(/\s+/).includes(query.className)) {
      // The candidate reply precedes the next WebKit frame. A just-added class
      // can only belong to the very same authored opening, checked at its start.
      const source=html && hint && files[hint.file];
      const end=source && layerOps.findOpeningTagEnd(source,hint.start)?.openEnd;
      if (!end || end===hint.end || !parseAttrMap(source.slice(hint.start,end)).class?.split(/\s+/).includes(query.className)) continue;
    }
    const effects = (node.runtimeAnimations ?? []).filter(effect=>{
      if (frame.requireEffectTrace || effect.observedSource) {
        if (effect.observedSource?.file!==site.file || effect.observedSource.start!==site.start) return false;
      }
      return matchesWAAPI(effect,frames,keys,duration,delay,options);
    });
    if (effects.length!==1) continue;
    const timing=effects[0]?.computedTiming;
    const clock = html && interval && duration===0 ?
      {begin:delay,length:0,reversed:false,editable:!timing?.iterationStart,timing} :
      animationClock(timing,duration,delay);
    if (clock) candidates.push({layerId:node.id,clock:{...clock,observedAt:frame.time},effect:effects[0],html});
  }
  return candidates.length===1 ? candidates[0] : null;
}

function findWaapiAnimations(files, acorn, frame) {
  const animations = [];
  for (const [file, src] of Object.entries(files || {})) {
    if (typeof src !== 'string' || !src.includes('animate')) continue;
    for (const { ast:parsed,code,baseOffset } of jsScripts(file,src,acorn)) {
      const mod=sourceIndex(baseOffset ? {[file]:code} : files).moduleFor(file);
      const ast=mod?.ast??parsed;
      const variables = new Map();
      walkScript(ast, node => {
        if (node.type === 'VariableDeclaration') for (const declaration of node.declarations) {
          if (declaration.id.type !== 'Identifier') continue;
          const name = declaration.id.name;
          const direct = jsMemberName(declaration.init?.callee)==='createElementNS' ?
            {dom:true,file,start:baseOffset+declaration.init.start} : null;
          variables.set(name,variables.has(name) || node.kind !== 'const' ? null : direct ?? selectorQuery(declaration.init));
        }
      });
      walkScript(ast, node => {
        if (node.type !== 'CallExpression' || jsMemberName(node.callee) !== 'animate') return;
        const [argument,options]=node.arguments;
        let array=argument;
        if (argument?.type==='Identifier') {
          const binding=mod?.lookup(argument);
          if (binding?.kind!=='const' || binding.written || binding.ambiguous ||
              binding.uses.length!==1 || binding.uses[0]!==argument) return;
          array=binding.init;
        }
        if (array?.type!=='ArrayExpression') return;
        const target = node.callee.object;
        const query = target.type === 'Identifier' ? variables.get(target.name) : selectorQuery(target);
        const optionsFields = staticObjectFields(options);
        const duration = Number(literalKeyframeValue(optionsFields?.get('duration')?.value) ?? literalKeyframeValue(options)) / 1000;
        const delay = Number(literalKeyframeValue(optionsFields?.get('delay')?.value) ?? 0) / 1000;
        const frames = waapiKeyframes(array);
        const fields = new Set(frames.flatMap(k=>[...(k.fields?.keys() ?? [])]));
        const properties = [...fields].filter(key=>!['offset','easing','composite'].includes(key));
        if (!properties.length) return;
        const interval=argument===array && standaloneInterval(ast,node,optionsFields,frames,properties,duration,delay);
        const owner = waapiOwner(query,files,frame,properties,duration,delay,interval,frames,optionsFields,
          {file,start:baseOffset+node.start});
        if (!owner) return;
        const {layerId,clock} = owner;
        const propMap = new Map();
        for (const key of frames) {
          for (const [property,field] of key.fields ?? []) {
            if (!properties.includes(property)) continue;
            const value = literalKeyframeValue(field.value);
            if (value === undefined) continue;
            if (!propMap.has(property)) propMap.set(property, []);
            propMap.get(property).push({ ...key, v:value,
              id:'waapi-'+layerId+'-'+property+'-'+key.index,t:timeAt(clock,key.offset) });
          }
        }
        const start = baseOffset + node.start;
        const selector=query.dom ? null : (query.tag??'')+(query.id?'#'+query.id:'')+(query.className?'.'+query.className:'');
        const consumers=selector && frame?.references?.selectorOwners([selector]);
        animations.push({layerId,consumers,effect:owner.effect, clock, duration:clock.begin+clock.length, frames, propMap, baseOffset,
          interval:owner.html && clock.begin===delay && clock.length===duration ? interval : undefined,
          arrayStart:baseOffset+array.start,arrayEnd:baseOffset+array.end,
          sourceLocation:{file,start,end:baseOffset+node.end,...lineColAt(src,start)}});
      });
    }
  }
  return animations.filter(item=>!item.effect || !animations.some(peer=>peer!==item &&
    item.layerId===peer.layerId && item.effect===peer.effect));
}

function extractWaapiTracks(files,acorn,frame) {
  return findWaapiAnimations(files,acorn,frame).flatMap(anim => {
    const { layerId, duration, sourceLocation, baseOffset } = anim;
    return [...anim.propMap].map(([propertyKey, keys]) => {
      const valueType = inferValueType(propertyKey, keys[0].v);
      return {
        id: stableTrackId(layerId, layerId, propertyKey),
        layerId, instanceId: layerId, propertyKey, valueType, duration, sourceLocation,
        mechanism: 'waapi',clock:anim.clock,consumers:anim.consumers,standalone:!!anim.interval,effectId:anim.effect?.id,
        editable: anim.clock.editable && anim.frames.every(frame => frame.editable && (!frame.fields.has(propertyKey)
          || literalKeyframeValue(frame.fields.get(propertyKey).value) !== undefined)),
        keyframes: displayedStops(keys.map(k => {
          return { id: k.id, time: k.t,offset:k.offset,rawValue: String(k.v),easing:k.easing,
            sourceRef: { file: sourceLocation.file, start: baseOffset + k.node.start, end: baseOffset + k.node.end, jsKeyIndex: k.index } };
        }),anim.clock)
      };
    });
  });
}

function smilTransform(key,raw,requiredType) {
  const text = String(raw).trim();
  const names = {'transform.x':'translate','transform.y':'translate','transform.translate':'translate',
    'transform.rotation':'rotate','transform.scale':'scale'};
  let operation = text;
  if (Object.hasOwn(names,key)) {
    const args = key === 'transform.x' ? text+' 0' : key === 'transform.y' ? '0 '+text : text;
    operation = names[key]+'('+args+')';
  }
  const list = transformList(operation);
  if (list?.length !== 1 || list[0].name === 'matrix' || (requiredType && list[0].name !== requiredType))
    return null;
  return {type:list[0].name,value:list[0].values.join(' ')};
}

function motionPair(operation) {
  return operation.value.includes(' ') ? operation.value : operation.value+' 0';
}

// In SVG script elements the markup parser consumes a literal <animate.../>
// before JavaScript sees it. Keep the string inside a CDATA section. The JS
// comments also let the source parser read the exact same statement and range.
const cdataOpen='/*<![CDATA[*/', cdataClose='/*]]>*/';
function needsScriptCDATA(file,src,at) {
  if (!/\.(svg|html?)$/i.test(file)) return false;
  function containsScript(node) {
    const loc=node.sourceCodeLocation;
    if (node.tagName==='script' && node.namespaceURI==='http://www.w3.org/2000/svg' &&
        loc?.startTag?.endOffset<=at && at<=loc.endTag?.startOffset) {
      const prefix=src.slice(loc.startTag.endOffset,at);
      return prefix.lastIndexOf('<![CDATA[')<=prefix.lastIndexOf(']]>');
    }
    return node.childNodes?.some(containsScript);
  }
  return containsScript(parseMarkup(file,src,()=>{}));
}

function planInsertSmil({ files, span, payload, preview }) {
  const src = files[span.file];
  if (!span.dom && /\.html?$/i.test(span.file)) {
    const isSVG=node=>node.sourceCodeLocation?.startTag?.startOffset===span.openStart ?
      node.namespaceURI==='http://www.w3.org/2000/svg' : node.childNodes?.some(isSVG);
    const svg=preview ? preview.svg ??= isSVG(parseMarkup(span.file,src,()=>{})) : isSVG(parseMarkup(span.file,src,()=>{}));
    if (!svg) return {ok:false,reason:'SMIL 只能用于 SVG 命名空间的元素'};
  }
  const { action = 'upsert', propertyKey, time, value, inInterp, outInterp } = payload;
  if (!['create', 'upsert'].includes(action) || payload.keyframeId || payload.keyframeIds?.length)
    return {ok:false,reason:'未找到对应的 SMIL 动画标签'};
  if (!supportsAnimationProperty(propertyKey,span.tag) || !Number.isFinite(time) || time < 0 ||
      value == null || !String(value).trim() || String(value).includes(';'))
    return {ok:false,reason:'创建 SMIL 关键帧需要有效的属性、时间和单个值'};
  const isTransform = propertyKey === 'transform' || propertyKey.startsWith('transform.');
  const operation = isTransform && smilTransform(propertyKey,value);
  // A CSS transform overrides an animated presentation attribute in WebKit.
  // animateMotion adds a separate native translation without replacing CSS.
  const motion = isTransform && cssTransformActive(payload.evidence,
    !span.dom && readAttrSpan(src,span.openStart,span.openEnd,'style')?.raw);
  if (motion && operation?.type !== 'translate')
    return {ok:false,reason:'CSS 控制的变换仅支持叠加位移，请使用 translate(x y)'};
  if (isTransform && !operation) return {ok:false,reason:'一个 SMIL 变换轨道需要一种受支持的变换函数'};
  const smilTag = motion ? 'animateMotion additive="sum"' : isTransform ?
    `animateTransform attributeName="transform" type="${operation.type}" additive="sum"` :
    `animate attributeName="${propertyKey}"`;
  const stop = motion ? motionPair(operation) : isTransform ? operation.value : value;
  const calcAttr = outInterp === 'hold' || inInterp === 'hold' ? ' calcMode="discrete"' : motion ? ' calcMode="linear"' : '';
  // The first user stop is an actual single value at begin. Do not synthesize a
  // matching zero-time key or an end stop to pad the native animation.
  const smilMarkup = `<${smilTag} values="${escapeAttr(stop)}" begin="${time}s" dur="1s" fill="freeze"${calcAttr}/>`;
  if (span.dom) {
    if (/['\\\n\r]/.test(smilMarkup))
      return {ok:false,reason:'动画无法作为独立的 SVG 字符串嵌入脚本'};
    const {name,at}=span.dom;
    const wrap=preview ? preview.cdata ??= needsScriptCDATA(span.file,src,at) : needsScriptCDATA(span.file,src,at);
    const insert=name+".insertAdjacentHTML('beforeend', '"+smilMarkup+"');";
    const after=";\n"+(wrap ? cdataOpen+insert+cdataClose : insert);
    return {ok:true,edits:[{file:span.file,start:at,end:at,before:'',after}]};
  }
  if (span.selfClosing) {
    const openTag = src.slice(span.openStart, span.openEnd);
    const expandedOpen = openTag.replace(/\/\s*>$/, '>');
    const indent = detectIndent(src, span.openStart);
    const after = `${expandedOpen}\n${indent}  ${smilMarkup}\n${indent}</${span.tag}>`;
    return {
      ok: true,
      edits: [{ file: span.file, start: span.openStart, end: span.openEnd, before: openTag, after }]
    };
  }
  const indent = detectIndent(src, span.openStart) + '  ';
  return {
    ok: true,
    edits: [{ file: span.file, start: span.closeStart, end: span.closeStart, before: '', after: `${indent}${smilMarkup}\n` }]
  };
}

function selectAnimation(candidates, sourceLocation) {
  if (sourceLocation) {
    const exact = candidates.filter(item => {
      const loc = item.sourceLocation;
      return loc.file === sourceLocation.file && loc.start === sourceLocation.start && loc.end === sourceLocation.end;
    });
    return exact.length === 1 ? exact[0] : null;
  }
  return candidates.length === 1 ? candidates[0] : null;
}

function planEditSmilKeyframe({ files, payload, preview }) {
  const tracks = preview?.tracks ?? extractSmilTracks(files,payload.frame);
  const candidates = tracks.filter(t=>t.mechanism === 'svgSMIL' && t.layerId === payload.layerId &&
    t.propertyKey === payload.propertyKey);
  const track = selectAnimation(candidates, payload.sourceLocation);
  if (track?.editable) {
    if (track.shared && payload.scope !== 'global')
      return {ok:false,needsScopeConfirmation:true,reason:'该 SMIL 动画位于共享定义中，请确认修改范围'};
    const { file, start, end } = track.sourceLocation;
    const local=atSourcePhase(payload,track.clock);
    if (!local) return {ok:false,reason:'播放头不在此动画的有效重复区间'};
    return planEditSmilTagAtRange({ file, src: files[file], start, end, payload:local, clock:track.clock });
  }
  if (candidates.length || payload.sourceLocation) return { ok: false, reason: 'SMIL 轨道源码位置无效或不唯一' };
  const binding = payload.evidence?.binding;
  if (binding?.kind==='dom') return planInsertSmil({files,span:binding,payload,preview});
  if (payload.evidence && binding?.kind !== 'tag') return {ok:false,reason:'缺少可验证的 SVG 元素范围'};
  const found = preview?.span ? {ok:true,span:preview.span} :
    resolveElementSpan(files,payload.layerId,binding ?? payload.sourceHint);
  if (!found.ok) return found;
  return planInsertSmil({ files, span: found.span, payload });
}

function planEditSmilTagAtRange({ file, src, start, end, payload, clock }) {
  const script = payload.evidence?.binding?.dom?.animations.find(s=>s.start===start && s.end===end);
  if (script && /['\\\n\r]/.test(payload.value ?? '')) return {ok:false,reason:'无效的脚本动画值'};
  const rawTag = src.slice(start, end);
  const tag = /^<(animate|animateTransform|animateMotion)(?=[\s/>])/i.exec(rawTag)?.[1];
  if (!tag) return { ok: false, reason: '仅支持直接编辑 SMIL 值序列' };
  const attrs = parseAttrMap(rawTag);
  if ([attrs.values, attrs.from, attrs.to, attrs.keyTimes].some(value => value?.includes('${'))) {
    return { ok: false, reason: 'SMIL 关键帧含有动态表达式' };
  }
  if (payload.value != null) {
    if (!String(payload.value).trim() || String(payload.value).includes(';'))
      return {ok:false,reason:'请提供单个 SMIL 值'};
    const motion = tag.toLowerCase() === 'animatemotion';
    if (motion || tag.toLowerCase() === 'animatetransform') {
      const operation = smilTransform(payload.propertyKey,payload.value,motion ? 'translate' : attrs.type);
      if (!operation) return {ok:false,reason:motion ? '位移轨道需要 translate(x y)' : '请保持当前轨道的变换类型'};
      payload = {...payload,value:motion ? motionPair(operation) : operation.value};
    }
  }
  const begin = parseSmilTimeSeconds(attrs.begin, 0);
  const dur = parseSmilTimeSeconds(attrs.dur, 1);
  const values = parseSmilValues(attrs);
  const times = attrs.keyTimes?.split(';').map(Number);
  const rawSplines = attrs.keySplines?.split(';') ?? [];
  const splines = rawSplines.map(s => s.trim().split(/[\s,]+/).map(Number));
  let mode = attrs.calcMode ?? 'linear';
  const keys = values.map((v, index) => ({
    index,
    id: 'smil-' + payload.layerId + '-' + payload.propertyKey + '-' + index,
    t: begin + dur * (times?.length === values.length && Number.isFinite(times[index])
      ? times[index] : (values.length === 1 ? 0 : index / (mode === 'discrete' ? values.length : values.length - 1))),
    v,
    easing: mode === 'discrete' ? 'steps(1, end)' :
      mode === 'spline' && smilCurve(splines[index])
      ? formatBezier(splines[index]) : 'linear'
  }));
  const result = editSequence(keys, payload, clock.repeating ? {min:begin,max:begin+dur} : {min:Math.min(0,begin)});
  if (!result.ok) return result;
  const { items } = result;
  if (!items.length) {
    if (script) {
      let {statementStart:start,statementEnd:end}=script;
      if (src.slice(start-cdataOpen.length,start)===cdataOpen && src.startsWith(cdataClose,end)) {
        start-=cdataOpen.length;
        end+=cdataClose.length;
      }
      return {ok:true,edits:[{file,start,end,before:src.slice(start,end),after:''}]};
    }
    const close = findElementClose(src, tag, end, /\/\s*>$/.test(rawTag));
    if (!close) return { ok: false, reason: '未找到 SMIL 元素结束位置' };
    const deletion = layerOps.expandLineDeletion(src, start, close.closeEnd);
    return { ok: true, edits: [{ file, ...deletion, before: src.slice(deletion.start, deletion.end), after: '' }] };
  }

  if (payload.action === 'setEase') {
    // SMIL uses one calcMode, with a separate spline for each outgoing
    // interval. A discrete hold cannot coexist with continuous intervals.
    const segments = items.length > 1 ? items.slice(0,-1) : items;
    const modes = segments.map(k => inspectTimingFunction(k.easing).outInterp);
    if (modes.includes('hold') && modes.some(m => m !== 'hold'))
      return {ok:false,reason:'SMIL 无法混合保持与连续插值，请选择所有出段的起始关键帧后切换模式'};
    if (mode === 'discrete' && !modes.includes('hold') && items.length > 1 && items.at(-1).t < begin + dur - 1e-6)
      return {ok:false,reason:'切换模式会截断末帧的保持时间，请先将末帧移动到动画终点'};
    if (segments.some(k=>inspectTimingFunction(k.easing).bezierSpline?.some(n=>n<0 || n>1)))
      return {ok:false,reason:'SMIL 的控制点必须在 0 到 1 之间'};
    mode = modes.includes('hold') ? 'discrete' : modes.includes('bezier') ? 'spline' : 'linear';
  }

  if (new Set(items.map(k=>k.t)).size !== items.length)
    return {ok:false,reason:'SMIL 目标时间已存在关键帧'};
  // Discrete series can hold the last value for part of the original duration.
  if (clock.repeating && (Math.abs(items[0].t-begin)>1e-6 ||
      items.length>1 && mode!=='discrete' && Math.abs(items.at(-1).t-begin-dur)>1e-6))
    return {ok:false,reason:'移动或删除端点会改变原有重复周期'};
  const nextBegin = clock.repeating ? begin : items[0].t;
  const last = items.at(-1).t;
  const nextDur = clock.repeating || items.length === 1 ? dur :
    (mode === 'discrete' ? Math.max(begin+dur,last) : last) - nextBegin;
  if (items.length === 1 && mode === 'spline') mode = 'linear';
  const format = n => String(Number(n.toPrecision(15)));
  const updates = payload.action === 'setEase' ? {} : {
    from: null, to: null, by: null,
    values: items.map(k => k.v).join(';'),
    begin: nextBegin === begin ? undefined : format(nextBegin) + 's',
    dur: nextDur === dur ? undefined : format(nextDur) + 's'
  };
  if (payload.action !== 'setEase' || (!attrs.keyTimes && mode !== 'linear'))
    updates.keyTimes = items.length === 1 ? null : items.map(k => format((k.t - nextBegin) / nextDur)).join(';');
  updates.calcMode = mode !== 'linear' || attrs.calcMode || payload.action === 'setEase' ? mode : undefined;
  updates.keySplines = mode === 'spline' && items.length > 1
    ? items.slice(0, -1).map(k => {
      if (keys[k.index]?.easing === k.easing && attrs.calcMode === 'spline' && rawSplines[k.index])
        return rawSplines[k.index];
      return (inspectTimingFunction(k.easing).bezierSpline ?? [0, 0, 1, 1])
        .map(format).join(' ');
    }).join(';') : null;
  let nextTag = rawTag;
  for (const [name, value] of Object.entries(updates)) {
    if (value !== undefined) nextTag = upsertAttributeInOpeningTag(nextTag, name, value);
  }
  return { ok: true, edits: [{ file, start, end, before: rawTag, after: nextTag }] };
}

function decodeAttributeReferences(value) {
  const entities = { amp: '&', quot: '"', apos: "'", lt: '<', gt: '>' };
  return value.replace(/&(amp|quot|apos|lt|gt);/g, (_, name) => entities[name]);
}

function jsStringLiteral(value,source) {
  if (source?.raw?.startsWith('"')) return JSON.stringify(value).replace(/</g,'\\x3c');
  return "'" + JSON.stringify(value).slice(1, -1).replace(/'/g, "\\'").replace(/</g, '\\x3c') + "'";
}

function planEditWaapiKeyframe({ files, payload, acorn, animations = findWaapiAnimations(files,acorn,payload.frame).filter(t => t.layerId === payload.layerId) }) {
  const property = payload.propertyKey;
  if (['offset', 'easing', 'composite'].includes(property)) return { ok: false, reason: '不能把 WAAPI 元数据作为动画属性编辑' };
  const matching = animations.filter(anim => anim.propMap.has(property));
  const anim = selectAnimation(matching, payload.sourceLocation);
  if (!anim) return { ok: false, reason: 'WAAPI 动画源码位置无效或不唯一' };
  const { clock, frames, baseOffset, sourceLocation, arrayStart, arrayEnd } = anim;
  if (!clock.editable) return {ok:false,reason:'WAAPI 从非零迭代偏移开始，无法直接计算源停点时间'};
  if (!frames.every(f => f.editable && (!f.fields.has(property) || literalKeyframeValue(f.fields.get(property).value) !== undefined))) {
    return { ok: false, reason: 'WAAPI 关键帧包含动态或歧义声明' };
  }
  const src = files[sourceLocation.file];
  const file = sourceLocation.file;
  const raw = node => src.slice(baseOffset + node.start, baseOffset + node.end);
  const keys = (anim.propMap.get(property) ?? []).slice().sort((a, b) => a.t - b.t);
  const result = anim.interval ? editSequence(keys,payload) :
    editEffect(keys,clock,payload);
  if (!result.ok) return result;
  if (anim.interval && !result.items.length) {
    const {start,end}=sourceLocation;
    return {ok:true,edits:[{file,start,end,before:src.slice(start,end),after:''}]};
  }
  if (anim.interval && new Set(result.items.map(k=>k.t)).size!==result.items.length)
    return {ok:false,reason:'同一属性在目标时间已有关键帧'};
  const interval=anim.interval && intervalEdits(anim,result.items,src);
  const timing=interval?.edits ?? [];

  const slots = frames.map(f => ({
    ...f,
    next: new Map([...f.fields].map(([name, node]) => [name, raw(node)])),
    t: timeAt(clock,f.offset),
    remove: false
  }));
  const editsByIndex = new Map(result.items.filter(k => k.index != null).map(k => [k.index, k]));
  const hasAnimationFields = fields => [...fields.keys()].some(key => !['offset', 'easing', 'composite'].includes(key));
  for (const key of keys) {
    const next = editsByIndex.get(key.index);
    if (!next || next.t !== key.t) {
      const slot = slots[key.index];
      slot.next.delete(property);
      slot.remove = !hasAnimationFields(slot.next);
    }
  }

  for (const key of result.items) {
    const original = key.index != null ? slots[key.index] : null;
    const sourceField = key.fields?.get(property);
    const sourceValue = literalKeyframeValue(sourceField?.value);
    const easing = key.easing ?? 'linear';
    const composite = key.fields?.get('composite');
    const compositeSource = composite ? raw(composite) : undefined;
    let slot = original?.t === key.t ? original : slots.find(s => !s.remove && s.t === key.t
      && !s.next.has(property) && s.easing === easing && s.next.get('composite') === compositeSource);
    if (!slot) {
      slot = { t: key.t, next: new Map(), easing, order: slots.length };
      if (compositeSource) slot.next.set('composite', compositeSource);
      slots.push(slot);
    }
    const fieldName = sourceField ? raw(sourceField.key) : jsStringLiteral(waapiKey(property));
    const number = Number(key.v);
    const value = typeof key.v === 'number' || (typeof sourceValue === 'number' && String(key.v).trim() && Number.isFinite(number))
      ? String(number) : jsStringLiteral(String(key.v),sourceField?.value);
    slot.next.set(property, key.v === sourceValue && sourceField ? raw(sourceField) :
      replaceField(slot,property,fieldName,value));
    if (easing !== slot.easing || (!slot.node && easing !== 'linear')) {
      if (slot.fields && [...slot.fields.keys()].some(key=>!['offset','easing','composite',property].includes(key)))
        return {ok:false,reason:'该原生效果的缓动与其他属性共享，请先分离效果'};
      slot.next.set('easing',replaceField(slot,'easing','easing',jsStringLiteral(easing,slot.fields?.get('easing')?.value)));
    }
  }

  function replaceField(slot,name,key,value) {
    const field=slot.fields?.get(name);
    return field ? raw(field).slice(0,field.value.start-field.start)+value+raw(field).slice(field.value.end-field.start) : key+': '+value;
  }
  const layoutChanged=slots.length!==frames.length || slots.some(s=>s.remove);
  const active=slots.filter(s=>!s.remove).sort((a,b)=>(clock.reversed ? b.t-a.t : a.t-b.t) ||
    (a.index??a.order)-(b.index??b.order));
  function render(slot) {
    if (interval) {
      const offset=interval.length ? offsetAt(interval,slot.t) : 1;
      if (slot.offset!==offset) slot.next.set('offset',replaceField(slot,'offset','offset',String(offset)));
    } else if (layoutChanged && typeof slot.fields?.get('offset')?.value?.value!=='number') {
      slot.next.set('offset',replaceField(slot,'offset','offset',String(offsetAt(clock,slot.t))));
    }
    const values=[...slot.next.values()];
    if (!slot.node) return '{ '+values.join(', ')+' }';
    return rewriteList(src,baseOffset,slot.node,slot.node.properties,values);
  }
  // The separators and comments between existing objects belong to the
  // author. An unchanged slot is never reprinted by the generated-code path.
  const entries=active.map(render);
  const edits=[...timing];
  for (const [i,frame] of frames.entries()) {
    const start=baseOffset+frame.node.start, end=baseOffset+frame.node.end;
    if (i>=entries.length) {
      const separator=i ? listComma(src,baseOffset+frames[i-1].node.end,start) :
        listComma(src,baseOffset+frames.at(-1).node.end,arrayEnd-1);
      if (separator!=null) edits.push({file,start:separator,end:separator+1,before:',',after:''});
    }
    const edit=changedText(file,start,src.slice(start,end),entries[i]??'');
    if (edit) edits.push(edit);
  }
  if (entries.length>frames.length) {
    const pos=baseOffset+frames.at(-1).node.end;
    const gap=src.slice(arrayStart,arrayEnd).includes('\n') ? '\n'+detectIndent(src,pos) : ' ';
    edits.push({file,start:pos,end:pos,before:'',after:', '+entries.slice(frames.length).join(','+gap)});
  }
  return {ok:true,edits};
}

function listComma(src,start,end) {
  const comma=/^(?:\s|\/\*[\s\S]*?\*\/|\/\/[^\n]*\n)*,/.exec(src.slice(start,end));
  return comma && start+comma[0].length-1;
}

function rewriteList(src,base,node,fields,values) {
  let text=src.slice(base+node.start,base+node.end);
  if (values.length>fields.length) {
    const at=fields.at(-1).end-node.start;
    text=text.slice(0,at)+', '+values.slice(fields.length).join(', ')+text.slice(at);
  }
  for (let i=fields.length-1;i>=0;i--) {
    const {start,end}=fields[i];
    text=text.slice(0,start-node.start)+(values[i]??'')+text.slice(end-node.start);
    if (i>=values.length) {
      const at=listComma(src,base+fields[i-1].end,base+start)-base-node.start;
      text=text.slice(0,at)+text.slice(at+1);
    }
  }
  return text;
}

function changedText(file,base,before,after) {
  if (before===after) return;
  let start=0, end=before.length, last=after.length;
  while (before[start]===after[start]) start++;
  while (end>start && last>start && before[end-1]===after[last-1]) { end--; last--; }
  return {file,start:base+start,end:base+end,before:before.slice(start,end),after:after.slice(start,last)};
}

function cssKeyframeOffset(selector) {
  const text = selector.trim().toLowerCase();
  if (text === 'from') return 0;
  if (text === 'to') return 1;
  if (!/^(?:\d+(?:\.\d+)?|\.\d+)%$/.test(text)) return null;
  const offset = parseFloat(text) / 100;
  return offset <= 1 ? offset : null;
}

function planEditCssKeyframe({ files, payload, model, postcss }) {
  const { sourceLocation, layerId, propertyKey, action = 'upsert' } = payload;
  if (!postcss || !/^(?:--[\w-]+|-?[a-z][\w-]*)$/i.test(propertyKey) || propertyKey === 'animation-timing-function') {
    return { ok: false, reason: '无法编辑该 CSS 关键帧属性' };
  }
  const candidates = extractCssKeyframeTracks(files,payload.frame).filter(t => t.layerId === layerId && t.propertyKey === propertyKey);
  const track = selectAnimation(candidates, sourceLocation);
  if (!track?.editable) return { ok: false, reason: 'CSS @keyframes 规则不唯一或不可编辑' };
  if (track.shared && payload.scope !== 'global')
    return {ok:false,needsScopeConfirmation:true,reason:'修改此 CSS 动画会影响所有使用该定义的对象，请确认共享范围'};
  const loc = track.sourceLocation;
  const file = loc?.file;
  const src = files[file];
  if (typeof src !== 'string' || !Number.isInteger(loc.start) || !Number.isInteger(loc.end)
    || loc.start < 0 || loc.end <= loc.start || loc.end > src.length) {
    return { ok: false, reason: '未找到 CSS @keyframes 源码位置' };
  }

  const before = src.slice(loc.start, loc.end);
  const {clock} = track;
  const frames = [];
  let rule;
  const timingProperty = 'animation-timing-function';
  try {
    const root = postcss.parse(before, { from: undefined });
    rule = root.first;
    if (root.nodes.length !== 1 || rule.type !== 'atrule' || !/^(?:-webkit-)?keyframes$/i.test(rule.name)) throw new Error();
    const offsets = new Set();
    for (const node of rule.nodes) {
      if (node.type === 'comment') continue;
      const offset = node.type === 'rule' ? cssKeyframeOffset(node.selector) : null;
      if (offset == null || offsets.has(offset) || node.nodes.some(n => !['decl', 'comment'].includes(n.type))) throw new Error();
      offsets.add(offset);
      const declarations = node.nodes.filter(n => n.type === 'decl' && n.prop === propertyKey);
      if (declarations.length > 1) throw new Error();
      frames.push({ node,offset,t:timeAt(clock,offset), declaration: declarations[0],
        timing: node.nodes.findLast(n => n.type === 'decl' && n.prop === timingProperty) });
    }
  } catch {
    return { ok: false, reason: 'CSS @keyframes 包含歧义停点或无法解析' };
  }

  const keys = frames.filter(f => f.declaration).map(f => {
    const start = loc.start + f.node.source.start.offset;
    const inspected = track?.keyframes.find(k => k.sourceRef.start === start);
    return { ...f, id: inspected?.id ?? f.node.selector, index: frames.indexOf(f), v: f.declaration.value,
      easing: inspected?.sourceEasing ?? f.timing?.value ?? 'linear' };
  }).sort((a, b) => a.t - b.t);
  const result = editEffect(keys,clock,payload);
  if (!result.ok) return result;
  if (new Set(result.items.map(k => k.t)).size !== result.items.length) {
    return { ok: false, reason: 'CSS @keyframes 的目标时间已存在关键帧' };
  }

  let value = null;
  if (payload.value != null && ['upsert', 'create', 'update'].includes(action)) {
    try {
      const test = postcss.parse('x{' + propertyKey + ':' + String(payload.value) + '}');
      value = test.first?.first;
      if (test.nodes.length !== 1 || test.first.nodes.length !== 1 || value?.type !== 'decl' || !value.value) throw new Error();
    } catch {
      return { ok: false, reason: '关键帧值不是有效的单一 CSS 声明' };
    }
  }

  const updatedTimes = new Map(result.items.filter(k => k.index != null).map(k => [k.index, k.t]));
  for (const key of keys) {
    if (updatedTimes.get(key.index) !== key.t) key.declaration.remove();
  }
  for (const key of result.items) {
    let target = frames.find(f => f.t === key.t);
    if (!target) {
      const selector = Number((100 * offsetAt(clock,key.t)).toPrecision(15)) + '%';
      const node = postcss.rule({ selector });
      const subsequent = frames.find(f => clock.reversed ? f.t < key.t : f.t > key.t);
      if (subsequent) rule.insertBefore(subsequent.node, node);
      else rule.append(node);
      target = { node };
    }
    const declaration = target.node.nodes.find(n => n.type === 'decl' && n.prop === propertyKey);
    const changedValue = value && (!key.declaration || key.v !== key.declaration.value);
    const nextDeclaration = changedValue ? value : key.declaration;
    if (!declaration) target.node.append(nextDeclaration.clone());
    else if (changedValue) {
      declaration.value = value.value;
      if (value.important) declaration.important = true;
    }

    const original=keys.find(k=>k.t===key.t);
    const writeEasing=key.easing && key.easing!==(original?.easing??target.timing?.value??'linear');
    if (writeEasing) {
      if (target.node.nodes.some(n=>n.type==='decl' && n.prop!==timingProperty && n.prop!==propertyKey))
        return {ok:false,reason:'此 CSS 停点的缓动与其他属性共享，请先分离效果'};
      if (target.timing) target.timing.value = key.easing;
      else target.node.append({ prop: timingProperty, value: key.easing });
    }
  }
  for (const frame of frames) {
    if (frame.declaration && !frame.node.nodes.some(n => n.type === 'decl' && n.prop !== timingProperty)) frame.node.remove();
  }
  const edit=changedText(file,loc.start,before,rule.toString());
  return {ok:true,edits:edit?[edit]:[]};
}

module.exports={
  cssSources,extractDefsCatalog,extractSmilTracks,extractCssKeyframeTracks,findWaapiAnimations,extractWaapiTracks,
  planEditSmilKeyframe,planEditWaapiKeyframe,planEditCssKeyframe
};
