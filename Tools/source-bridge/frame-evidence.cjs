'use strict';

const {referenceGraph,affectedOwners}=require('./reference-graph.cjs');
const {stableTrackId,valueRate}=require('./keyframe-sequence.cjs');
const {jsTracks,bindings:jsBindings,localSeconds}=require('./js-animation.cjs');
const {mapTime,playheadSample}=require('./native-sampling.cjs');
const {htmlTarget,htmlAnimationIssue,cssKey}=require('./html-animation.cjs');
const {cssSources,extractDefsCatalog,extractSmilTracks,extractCssKeyframeTracks,extractWaapiTracks}=require('./native-effects.cjs');
const {walkScript}=require('./runtime/engine/source-graph.cjs');
const {timeScope,jsMemberName,sourceLocation}=require('./source-proof.cjs');
const {parseMarkup} = require('./runtime/engine/source-syntax.cjs');
const {htmlElements,htmlNS}=require('./html-ops.cjs');
const {traceDOM,jsScripts} = require('./runtime/engine/dom-bindings.cjs');
const acorn = require('./runtime/node_modules/acorn');
const {sourceHint, resolveBinding, workspaceRevision} = require('./source-translator.cjs');
const {resolveElementSpan,openingTagQuote,findOpeningTagEnd} = require('./layer-ops.cjs');

// Insert evidence in an isolated copy only. Offsets always refer to the uninstrumented document.
function traceDocument(snapshot, file, attribute) {
  if (!/\.(svg|html?)$/i.test(file)) return;
  const {createHash} = require('node:crypto');
  const text = snapshot.files[file];
  const edits = [];
  const counts = new Map();
  const document=parseMarkup(file,text,()=>{});
  const html=/\.html?$/i.test(file) ? htmlElements(document) : new Map();
  function visit(node, parent) {
    const tag = node.tagName;
    const loc = node.sourceCodeLocation?.startTag;
    const element=html.get(loc?.startOffset);
    const svg=node.namespaceURI==='http://www.w3.org/2000/svg' || /\.svg$/i.test(file);
    if (loc && tag && (element || (svg && (tag === 'svg' || parent)))) {
      const start = loc.startOffset, end = loc.endOffset;
      const index = snapshot.originTable.length;
      const idAttr = node.attrs.find(a => a.name === 'id')?.value;
      const line = text.slice(0,start).split('\n').length;
      // Document IDs may be repeated. Count occurrences separately from
      // anonymous siblings and keep the parent fingerprint a fixed size.
      const key = (element ? 'html:' : '') + (idAttr ? '#' + idAttr : parent + '/' + tag);
      const ordinal = counts.get(key) ?? 0;
      counts.set(key,ordinal+1);
      const stableKey = createHash('sha256').update(JSON.stringify([file,key,ordinal])).digest('hex');
      snapshot.originTable.push({index,file,start,end,line,column:start-text.lastIndexOf('\n',start-1),
        tag,idAttr,stableKey,elementEnd:node.sourceCodeLocation.endOffset,
        ...(node.namespaceURI===htmlNS?{html:true}:{}), ...(element?{elementPath:element.path}:{})});
      edits.push({at:start+text.slice(start,end).match(/^<[^\s/>]+/)[0].length,text:' '+attribute+'="'+index+'"'});
      parent = stableKey;
    }
    for (const child of node.childNodes || []) {
      // HTML wrappers must not change the identities of pre-existing SVG roots.
      visit(child,element && child.tagName==='svg' ? '' : parent);
    }
  }
  visit(document,'');
  if (text.includes('createElementNS') || text.includes('animate')) {
    for (const script of jsScripts(file,text,acorn)) {
      traceDOM({...script,file,source:text,entries:snapshot.originTable,insertions:edits,attribute});
    }
  }
  let result = text;
  for (const edit of edits.sort((a,b)=>b.at-a.at))
    result = result.slice(0,edit.at)+edit.text+result.slice(edit.at);
  snapshot.files[file] = result;
}

// Index source declarations for identity transport only. This index grants
// no track, timing or edit capability. Those always require a real consumer.
function traceEffects(snapshot,files) {
  const seen=new Set();
  const add=(mechanism,file,start,end)=>{
    const address=JSON.stringify([mechanism,file,start]);
    if (seen.has(address) || !Number.isInteger(end) || end<=start) return;
    seen.add(address);
    const index=snapshot.originTable.length;
    snapshot.originTable.push({kind:'effect',index,...sourceLocation(file,files[file],start,end),
      mechanism,stableKey:'effect:'+mechanism});
  };
  for (const {file,start,rule} of cssSources(files).definitions)
    add('cssKeyframes',file,start+rule.source.start.offset,start+rule.source.end.offset);
  for (const {mod,node} of jsBindings(files)) add('jsKeyframes',mod.file,node.start,node.end);
  for (const [file,text] of Object.entries(files)) {
    if (typeof text!=='string') continue;
    for (const match of text.matchAll(/<(?:animate(?:Transform|Motion)?|set)(?=[\s/>])/gi))
      add('svgSMIL',file,match.index,findOpeningTagEnd(text,match.index)?.openEnd);
    if (text.includes('animate') && /\.(?:m?js|html?|svg)$/i.test(file)) {
      for (const {ast,baseOffset} of jsScripts(file,text,acorn)) walkScript(ast,node=>{
        if (node.type==='CallExpression' && jsMemberName(node.callee)==='animate')
          add('waapi',file,baseOffset+node.start,baseOffset+node.end);
      });
    }
  }
}

function bindFrame(session, {revision, nodes, timeTarget, time, duration, root, preview=false, previewProperties}) {
  if (workspaceRevision(session) !== revision || !Number.isFinite(time))
    throw Object.assign(Error('Frame revision changed'), {code:'STALE_MAPPING'});
  session.requiresFrame=true;
  const byId = new Map(), byElement = new Map(), calls = new Map();
  const rootHint = root ? sourceHint(session,{sourceOrigin:root}) : undefined;
  if (rootHint && rootHint.origin.tag!=='svg' && !(rootHint.origin.html && rootHint.origin.tag==='body'))
    throw Error('Root is not an SVG or HTML body element');
  const repeatedMarkup=new Set();
  for (const node of nodes) {
    if (node.runtimeAnimations) node.runtimeAnimations=node.runtimeAnimations.filter(effect=>effect.playState!=='idle');
    if (node.origin) {
      const hint = sourceHint(session,{sourceOrigin:node.origin,svgAttrs:node.svgAttrs});
      const entry = session.originTable[node.origin.index];
      if (entry.tag?.toLowerCase() !== node.tag.toLowerCase()) throw Error('Mismatched source tag');
      if (node.namespaceURI && (node.namespaceURI===htmlNS)!==!!entry.html)
        throw Object.assign(Error('命名空间与来源不一致'),{code:'STALE_MAPPING'});
      if (entry.elementEnd) {
        // A DOM copy carries its source's marker. All observed owners must
        // participate in scope and track resolution, including a lone survivor.
        if (byElement.has(entry.start) || node.origin.reusedMarkup || hint.memberCount>1)
          repeatedMarkup.add(entry.start);
        if (!byElement.has(entry.start)) byElement.set(entry.start,[]);
        byElement.get(entry.start).push(node.id);
      }
      if (node.origin.placementIndex!=null) {
        const slot=node.origin.placementIndex, place=session.trace?.placements?.[slot];
        if (!Number.isSafeInteger(slot) || place?.originIndex!==slot ||
            session.originTable[slot]?.kind!=='placement' || time<place.start ||
            time>=place.end && !(place.type==='implicit' && time===place.end))
          throw Object.assign(Error('摆放记录与实际消费点或时间不一致'),{code:'STALE_MAPPING'});
        hint.placement={...place,id:session.originTable[slot].stableKey};
      }
      node.hint = hint;
      if (hint.member) {
        const {site,selector}=hint.member;
        const key=JSON.stringify([site.file,site.start,selector]);
        calls.set(key,(calls.get(key)??0)+1);
      }
      for (const call of hint.calls) {
        if (Number.isSafeInteger(hint.iterationIndex)) {
          const key=JSON.stringify([call.file,call.start,hint.iterationIndex]);
          calls.set(key,(calls.get(key) ?? 0)+1);
        }
        if (call.kind!=='call') continue;
        const key=[call.file,call.start,node.tag].join(':');
        calls.set(key,(calls.get(key) ?? 0)+1);
      }
    }
    if (!preview && node.hint?.origin && node.identityStability!=='structural')
      session.compilerGraph?.observe({id:node.permanentId,definitions:[node.hint.origin],
        calls:node.hint.placement?[...node.hint.calls,node.hint.placement.source,node.hint.placement.consumer]:node.hint.calls,
        intervals:node.hint.placement?[node.hint.placement]:[],time});
    byId.set(node.id, byId.has(node.id) ? null : node);
  }
  const animationOwners = new Map();
  let html;
  const file = session.project.entry;
  if (/\.(svg|html?)$/i.test(file)) {
    function visit(node, parent) {
      const offset = node.sourceCodeLocation?.startTag?.startOffset;
      if (byElement.has(parent) && /^(animate|animateTransform|animateMotion|set)$/i.test(node.tagName))
        animationOwners.set(file+':'+offset,{ids:byElement.get(parent),shared:repeatedMarkup.has(parent)});
      for (const child of node.childNodes || []) visit(child,offset);
    }
    const document=parseMarkup(file,session.project.workspace.files[file],()=>{});
    if (/\.html?$/i.test(file)) {
      html=htmlElements(document);
      for (const start of repeatedMarkup) html.delete(start);
    }
    visit(document);
  }
  const bindings=new Map(), instances=[];
  const scope=timeScope(session.authorCues,timeTarget,time);
  if (scope.kind==='window' && !/\.m?js$/i.test(file)) {
    scope.kind='unbound';
    scope.reason='当前文档无法把此项修改限定在请求的时间内';
  }
  session.frameSerial=(session.frameSerial??0)+1;
  session.frame = {serial:session.frameSerial,requireEffectTrace:session.requireEffectTrace,revision,byId,animationOwners,scope,time,rootHint,calls,preview,html,bindings,repeatedMarkup,
    previewProperties:previewProperties && new Set(previewProperties)};
  session.frame.effectAnchors=new Map(session.originTable.filter(o=>o.kind==='effect').map(o=>[
    JSON.stringify([o.mechanism,o.file,o.start,o.end]),o.stableKey]));
  session.frame.duration=duration;
  session.frame.sceneTable=session.trace?.sceneTable;
  session.frame.intervals=(session.trace?.placements??[]).map(p=>({...p,id:session.originTable[p.originIndex].stableKey}));
  session.frame.references=referenceGraph(session.project.workspace.files,file,session.frame);
  // Publish the translator's actual patch site. An inner call in a shared
  // helper is often a valid navigation location but a different instance.
  for (const [id,node] of byId) {
    if (preview || !node?.runtime || !node.hint?.calls.length) continue;
    const {binding}=evidence(session,{},id);
    bindings.set(id,binding);
    if (binding?.kind!=='instance') continue;
    const {origin,calls}=node.hint;
    const site=calls.find(c=>c.kind==='call' && c.file===binding.file &&
      c.start===binding.start && c.end===binding.end);
    if (!site) continue;
    const {file,start,end,line,column,callee}=site;
    const callsite={file,start,end,line,column,label:callee};
    const definition=Number.isInteger(origin.fnStart) && origin.fnEnd>origin.fnStart
      ? {file:origin.file,start:origin.fnStart,end:origin.fnEnd,line:origin.fnLine,column:1,label:origin.fnName}
      : {file:origin.file,start:origin.start,end:origin.end,line:origin.line,column:origin.column,label:origin.tag};
    node.mapping={status:'exact',precision:'exact',sourceKind:'runtime-trace',file,start,end,callsite,definition};
    instances.push({id,permanentId:node.permanentId,callsite,definition});
  }
  return {instances};
}

function evidence(session, params, id) {
  const {files} = session.project.workspace, entry = session.project.entry, revision=workspaceRevision(session);
  const frame = session.frame;
  const node = frame?.byId.get(id);
  if (frame && (revision !== frame.revision || !node ||
      (node && params.permanentId && node.permanentId !== params.permanentId)))
    throw Object.assign(Error('请等待当前画面完成重新绑定'),{code:'STALE_MAPPING'});
  const mapping = node?.mapping ?? params.mapping;
  if (node?.three) return {files,entry,node,mapping,layerId:id,scope:frame.scope,three:node.three,preview:frame.preview};
  const hint = node ? node.hint : sourceHint(session,params,mapping);
  const tag = node?.tag || params.tag;
  const args = {files,entry,layerId:id,sourceHint:hint,mapping,tag,svgAttrs:params.svgAttrs};
  let binding = null, declaration = null;
  if (frame?.bindings?.has(id)) binding=frame.bindings.get(id);
  else if (hint?.origin?.dom) {
    if (!hint.memberCount && !hint.calls.length)
      binding={...hint.origin,kind:'dom',canAnimate:true};
  } else if (hint && /\.(svg|html?)$/i.test(hint.file)) {
    if (!frame?.repeatedMarkup?.has(hint.start) && !node?.origin?.reusedMarkup && !(hint.memberCount>1))
      binding = {...hint,kind:'tag',tag,canAnimate:true};
  } else if (hint || (!frame && mapping?.callsite)) binding = resolveBinding(args);
  if (!binding && !frame) {
    const hit = resolveElementSpan(files,id,hint);
    if (hit.ok) {
      const {file,openStart:start,openEnd:end,tag} = hit.span;
      const loc = {file,start,end};
      declaration = hit.span;
      binding = /\.(svg|html?)$/i.test(file) ? {...loc,kind:'tag',tag,canAnimate:true} :
        resolveBinding({...args,sourceHint:loc,tag});
    }
  }
  let html=!!hint?.origin?.html || node?.namespaceURI===htmlNS;
  if (binding?.kind==='tag' && /\.html?$/i.test(binding.file)) {
    const element=(frame ? frame.html : htmlElements(parseMarkup(binding.file,files[binding.file],()=>{})))?.get(binding.start);
    if (element || html) {
      html=true;
      const valid=element && element.path.length && element.node.tagName===binding.tag?.toLowerCase() &&
        element.node.sourceCodeLocation.startTag.endOffset===binding.end &&
        (!frame || (hint.origin.html && !hint.memberCount && !hint.calls.length &&
          JSON.stringify(node.elementPath)===JSON.stringify(element.path)));
      binding=valid ? Object.defineProperty({...binding,html:true},'element',{value:element}) : null;
    }
  } else if (html) binding=null;
  if (binding?.byKey && frame?.calls.get(JSON.stringify([binding.file,binding.start,binding.selector]))!==1) binding=null;
  if (binding?.kind==='instance' && !binding.byKey && binding.iterationIndex==null &&
      (frame?.calls.get([binding.file,binding.start,binding.tag].join(':'))??0)>1) binding=null;
  if (binding?.kind==='instance' && Number.isSafeInteger(binding.iterationIndex) &&
      (frame?.calls.get(JSON.stringify([binding.file,binding.start,binding.iterationIndex]))??0)>1) binding=null;
  if (node && (!node.runtime || frame.preview)) binding = null;
  if (frame?.scope?.kind==='unbound') binding=null;
  if (binding && frame?.scope?.kind==='window') binding={...binding,window:frame.scope.window};
  if (binding && node?.svgAttrs) binding.attributes=node.svgAttrs;
  let definition;
  if (frame?.scope?.kind!=='unbound' && !html && !binding && node?.runtime && !frame.preview && hint?.origin && !hint.origin.dom && !hint.origin.convertedFrom) {
    const {file,start}=hint;
    const end=findOpeningTagEnd(files[file],start)?.openEnd;
    if (end && files[file].slice(start,end).match(/^<([\w:-]+)/)?.[1]===tag) {
      definition={kind:'tag',file,start,end,tag,quote:openingTagQuote(file,files[file],start)};
    }
  }
  const result={files,entry,node,html,binding,scope:frame?.scope,definition,declaration,hint,mapping,layerId:id,preview:!!frame?.preview,previewProperties:frame?.previewProperties};
  const refs=affectedOwners(result,frame?.references ?? (!frame && referenceGraph(files,entry)));
  if (refs) {
    result.references=refs;
    result.definition=refs.unknown ? undefined : definition??binding;
    result.referenceSite=binding;
    result.binding=null;
  }
  return result;
}

const TICKS_PER_SECOND = 254016000000;

function secondsToTicks(sec) {
  const n = Number(sec);
  if (!Number.isFinite(n)) return 0;
  const scaled=n*TICKS_PER_SECOND;
  if (Math.abs(scaled)<=Number.MAX_SAFE_INTEGER) return Math.sign(n)*Math.round(Math.abs(scaled));
  // Convert the original decimal seconds, not the already rounded product.
  const [decimal,exponent]=Math.abs(n).toString().split('e');
  const [whole,fraction='']=decimal.split('.');
  const places=fraction.length-Number(exponent??0);
  const numerator=BigInt(whole+fraction)*BigInt(TICKS_PER_SECOND)*10n**BigInt(Math.max(0,-places));
  const denominator=10n**BigInt(Math.max(0,places));
  const ticks=(numerator+denominator/2n)/denominator;
  const limit=(1n<<61n)-1n;
  return String((n<0?-1n:1n)*(ticks>limit?limit:ticks));
}

function parseColorToRGBA(raw) {
  const s = String(raw || '').trim().toLowerCase();
  if (s === 'transparent') return { r: 0, g: 0, b: 0, a: 0 };
  if (/^#[0-9a-f]{3,8}$/i.test(s)) {
    let h = s.slice(1);
    if (h.length === 3 || h.length === 4) h = [...h].map(c => c + c).join('');
    if (h.length === 6 || h.length === 8) {
      return {
        r: parseInt(h.slice(0, 2), 16) / 255,
        g: parseInt(h.slice(2, 4), 16) / 255,
        b: parseInt(h.slice(4, 6), 16) / 255,
        a: h.length === 8 ? parseInt(h.slice(6, 8), 16) / 255 : 1
      };
    }
  }
  const m = s.match(/^rgba?\(([^)]+)\)$/);
  if (m) {
    const p = m[1].split(',').map(x => parseFloat(x.trim()));
    if (p.length >= 3 && p.slice(0, 3).every(Number.isFinite)) {
      return {
        r: Math.max(0, Math.min(1, p[0] / 255)),
        g: Math.max(0, Math.min(1, p[1] / 255)),
        b: Math.max(0, Math.min(1, p[2] / 255)),
        a: p.length >= 4 && Number.isFinite(p[3]) ? Math.max(0, Math.min(1, p[3])) : 1
      };
    }
  }
  return null;
}

function toWireAnimatedValue(kf, valueType) {
  const vt = valueType || kf.valueType || 'discrete';
  if (vt === 'scalar') {
    const n = kf.numericValue != null ? Number(kf.numericValue) : parseFloat(String(kf.rawValue ?? ''));
    if (Number.isFinite(n)) return { type: 'scalar', value: n };
  }
  if (vt === 'vec2') {
    if (Array.isArray(kf.vec2Value) && kf.vec2Value.length === 2) {
      return { type: 'vec2', value: [Number(kf.vec2Value[0]) || 0, Number(kf.vec2Value[1]) || 0] };
    }
    const nums = String(kf.rawValue ?? '').trim().split(/[\s,]+/).map(Number).filter(Number.isFinite);
    if (nums.length >= 2) return { type: 'vec2', value: [nums[0], nums[1]] };
  }
  if (vt === 'color') {
    const c = parseColorToRGBA(kf.rawValue);
    if (c) return { type: 'color', value: c };
  }
  // Note: for 'path' and 'discrete', send discrete SVG path / string over wire; Swift hydrates 'path' via VectorPathEngine.parse
  return { type: 'discrete', value: String(kf.rawValue ?? '') };
}

function toWireEaseList(easeOrSpline, isOut, rate) {
  if (!easeOrSpline) return [];
  if (Array.isArray(easeOrSpline)) {
    if (easeOrSpline.length === 4 && easeOrSpline.every(n => typeof n === 'number')) {
      // Convert normalized spline slopes to editor units per second.
      const [x1, y1, x2, y2] = easeOrSpline;
      if (isOut) {
        const inf = Math.max(0.01, Math.min(1, x1));
        return [{ speed: x1 > 1e-4 ? rate * y1 / x1 : 0, influence: inf }];
      } else {
        const inf = Math.max(0.01, Math.min(1, 1 - x2));
        return [{ speed: (1 - x2) > 1e-4 ? rate * (1 - y2) / (1 - x2) : 0, influence: inf }];
      }
    }
    return easeOrSpline.filter(e => e && typeof e.speed === 'number' && typeof e.influence === 'number');
  }
  if (typeof easeOrSpline === 'object' && typeof easeOrSpline.speed === 'number') {
    return [{ speed: easeOrSpline.speed, influence: easeOrSpline.influence ?? (1 / 3) }];
  }
  return [];
}

function toWireTrack(raw) {
  const perm = raw.objectPermanentId || raw.layerId || 'unknown';
  const inst = raw.instanceId || raw.layerId || perm;
  const stops=raw.keyframes??[];
  const rate=i=>stops[i] && stops[i+1] ?
    valueRate(stops[i].rawValue,stops[i+1].rawValue,stops[i+1].time-stops[i].time) : 1;
  const kfs = stops.map((k, idx) => ({
    id: String(k.id || `kf-${idx}`),
    time: secondsToTicks(k.time ?? 0),
    value: toWireAnimatedValue(k, raw.valueType),
    inInterp: ['linear', 'bezier', 'hold'].includes(k.inInterp) ? k.inInterp : 'linear',
    outInterp: ['linear', 'bezier', 'hold'].includes(k.outInterp) ? k.outInterp : 'linear',
    inEase: toWireEaseList(k.inEase || stops[idx-1]?.bezierSpline, false, rate(idx-1)),
    outEase: toWireEaseList(k.outEase || (idx<stops.length-1 ? k.bezierSpline : null), true, rate(idx)),
    continuous: Boolean(k.continuous),
    autoBezier: Boolean(k.autoBezier),
    muted: Boolean(k.muted),
    sourceRef: k.sourceRef || null
  }));
  const maxTick = kfs.reduce((m,k)=>BigInt(k.time)>BigInt(m)?k.time:m,secondsToTicks(Math.max(0,raw.duration??0)));
  const colorByMech = {
    jsKeyframes: '#7966E9',
    threeKeyframes: '#C98236',
    svgSMIL: '#3D8BFF',
    cssKeyframes: '#1FB28A',
    waapi: '#E0933B',
    procedural: '#8A8FA8'
  };
  return {
    id: raw.id,
    objectPermanentId: perm,
    instanceId: inst,
    layerId: raw.layerId || perm,
    layerLabel: raw.layerLabel || raw.layerId || perm,
    propertyKey: raw.propertyKey || 'value',
    displayName: raw.displayName || `${raw.layerId || perm} · ${raw.propertyKey || 'value'}`,
    mechanism: raw.mechanism || 'jsKeyframes',
    isRealKeyframeTrack: raw.isRealKeyframeTrack !== false && raw.mechanism !== 'procedural',
    valueType: raw.valueType || 'discrete',
    spatial: raw.valueType === 'vec2' && String(raw.propertyKey || '').includes('transform'),
    colorHex: colorByMech[raw.mechanism] || '#7966E9',
    editable: Boolean(raw.editable),
    shared: Boolean(raw.shared),
    playheadSample: raw.playheadSample,
    phase: raw.phase,
    keyframes: kfs,
    durationTicks: maxTick,
    sourceLocation: raw.sourceLocation || null
  };
}

function inspectAnimations({ files, entry, model, graph, acorn, frame }) {
  const smilEffects = [];
  const smil = extractSmilTracks(files,frame,smilEffects);
  const css = extractCssKeyframeTracks(files,frame);
  const waapi = extractWaapiTracks(files,acorn,frame);
  const jsKf = jsTracks(files,frame,entry);
  const defs = extractDefsCatalog(files);

  const three = require('./three-motion.cjs').tracks(files,frame);
  const rawTracks = [...jsKf, ...smil, ...css, ...waapi, ...three];
  for (const track of rawTracks) {
    const owner = frame?.byId?.get(track.layerId);
    if (!owner) continue;
    track.objectPermanentId = owner.permanentId;
    const {file,start,end}=track.sourceLocation;
    const anchor=track.anchor ?? frame.effectAnchors?.get(JSON.stringify([track.mechanism,file,start,end])) ??
      JSON.stringify([track.mechanism,file,files[file].slice(start,end)]);
    track.id=stableTrackId(owner.permanentId??owner.id,anchor,track.propertyKey);
    if (!owner.runtime || frame.preview) track.editable = false;
    if (!frame.preview && Number.isFinite(frame.time) && track.clock) {
      const {time}=frame, {period,fixed}=track.clock;
      const sourceTime=track.mechanism==='jsKeyframes'
        ? (period ? time%period : fixed ? track.keyframes[0].time : localSeconds(track.clock,time))
        : mapTime(track.clock,time)?.time;
      if (Number.isFinite(sourceTime)) track.phase={time,sourceTime};
      if (track.phase && track.clock.local) track.phase.rate=track.clock.local.rate;
      // An SVG base attribute remains independently readable even when a
      // SMIL effect or another native track supplies the composed value.
      if (track.mechanism==='jsKeyframes') track.playheadSample=playheadSample(track,owner,files,time);
    }
    if (htmlTarget({node:owner})) {
      const element=frame.html?.get(owner.hint?.start);
      if (htmlAnimationIssue({node:owner,binding:{element}},track.propertyKey)) track.editable=false;
    }
  }
  // A new preceding effect must never steal a selection. Indistinguishable
  // declarations may be displayed, but cannot be retargeted by position.
  const counts=new Map(), groups=new Map();
  for (const track of rawTracks) {
    const owner=JSON.stringify([track.layerId,track.propertyKey]);
    counts.set(track.id,(counts.get(track.id)??0)+1);
    groups.set(owner,(groups.get(owner)??0)+1);
  }
  for (const track of rawTracks) {
    if (counts.get(track.id)>1) {
      track.editable=false;
      track.id=stableTrackId(track.id,frame?.revision,track.sourceLocation.start);
    }
    if (groups.get(JSON.stringify([track.layerId,track.propertyKey]))!==1) continue;
    const owner=frame?.byId?.get(track.layerId);
    if (owner && !frame.preview && !['jsKeyframes','threeKeyframes'].includes(track.mechanism) &&
        smilEffects.filter(t=>t.layerId===track.layerId && t.propertyKey===track.propertyKey).length<=Number(track.mechanism==='svgSMIL'))
      track.playheadSample=playheadSample(track,owner,files,frame.time);
  }
  const drivers=new Map();
  const mark=(id,key)=>{
    if (!drivers.has(id)) drivers.set(id,new Set());
    drivers.get(id).add(key.split('.')[0]);
  };
  for (const track of [...rawTracks,...smilEffects]) mark(track.layerId,track.propertyKey);
  for (const node of frame?.byId?.values()??[]) {
    for (const effect of node?.runtimeAnimations??[]) for (const stop of effect.keyframes??[])
      for (const key of Object.keys(stop.properties??{})) mark(node.id,cssKey(key));
  }
  for (const p of model?.properties??[]) {
    const key=p.name==='gsap.opacity' ? 'opacity' : ['gsap.x','gsap.y'].includes(p.name) ? 'transform' : null;
    if (key) for (const target of [p.objectId,...p.targets??[]]) if (target) mark(target,key);
  }
  const tracks = rawTracks.map(toWireTrack);
  return {
    drivers,tracks,
    rawTracks,
    smilEffects,
    defs,
    summary: {
      totalRealTracks: tracks.length,
      jsKeyframeCount: jsKf.length,
      smilCount: smil.length,
      cssCount: css.length,
      waapiCount: waapi.length
    }
  };
}

module.exports={traceDocument,traceEffects,bindFrame,evidence,inspectAnimations,toWireTrack,secondsToTicks};
