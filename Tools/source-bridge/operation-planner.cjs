'use strict';

const {createHash}=require('node:crypto');
const {planInstanceStructure,paintOrder}=require('./instance-structure.cjs');
const {evidence,inspectAnimations,toWireTrack}=require('./frame-evidence.cjs');
const {referenceGraph,affectedOwners}=require('./reference-graph.cjs');
const vector=require('./vector-ops.cjs');
const {planImportAudioAsset,planImportImageAsset}=require('./asset-edits.cjs');
const {planPlacement}=require('./placement-edits.cjs');
const {operandEdit}=require('./expression-calculator.cjs');
const library=require('./asset-library.cjs');
const {planReorderShots}=require('./shot-ops.cjs');
const acorn=require('./runtime/node_modules/acorn');
const postcss=require('./runtime/node_modules/postcss');
const {validateReplacement}=require('./runtime/engine/model.cjs');
const {sourceHint,planAttributes,planGeometry,planExpression} = require('./source-translator.cjs');
const {propertyEvidence,inferValueType,geometryTargets,properties,supportsAnimationProperty,cssTransformActive} = require('./source-proof.cjs');
const {selectionIssue}=require('./keyframe-sequence.cjs');
const three=require('./three-edits.cjs');
const {htmlTarget,htmlAnimationIssue,planInsertHTML}=require('./html-animation.cjs');
const {planJSAnimation,transformList}=require('./js-animation.cjs');
const {findWaapiAnimations,extractCssKeyframeTracks,planEditSmilKeyframe,
  planEditWaapiKeyframe,planEditCssKeyframe}=require('./native-effects.cjs');
const {projectTransform,patchTransform,applyPoint,invertMatrix} = require('./runtime/engine/transform-engine.cjs');
const {parse:parseCSS} = require('./runtime/node_modules/postcss');
const layer = require('./layer-ops.cjs');
const {htmlProperties,normalizeHTMLValue,planHTMLStyle,layoutIssue,independentTranslation}=require('./html-ops.cjs');
layer.setTemplateParser(acorn);
const decline = reason => ({ok:false,previewOnly:true,reason});

// These CSS values are also the computed-style expectations of the candidate.
// Only SVG groups need isolation, including an explicit reset to pass through.
function blendStyles(binding,mode) {
  const passThrough=mode==='passThrough';
  const value=passThrough?'normal':normalizeHTMLValue('mix-blend-mode',mode);
  if (!value) return;
  const styles={'mix-blend-mode':value};
  if (!binding?.html && binding?.tag==='g') styles.isolation=passThrough?'auto':'isolate';
  return styles;
}

function attributes(ev, values, options = {}) {
  if (options.scope==='global' && ev?.definition) ev={...ev,binding:ev.definition};
  if (!ev?.binding) return decline(ev?.references?.reason??ev?.scope?.reason??'无法证明当前节点的独立修改范围');
  const styles = {...options.styles};
  if (Object.hasOwn(values,'mix-blend-mode')) {
    const {'mix-blend-mode':mode,...rest}=values;
    const blend=blendStyles(ev.binding,mode);
    if (!blend) return decline('需要有效的混合模式');
    values=rest;
    Object.assign(styles,blend);
  }
  if (ev.binding.html) {
    if (options.convertToPath || options.prependTransform) return decline('不可向 HTML 节点写入 SVG 几何属性');
    return planHTMLStyle(ev,{...values,...styles});
  }
  if (Object.keys(values).some(key => !properties.has(key) && key!=='data-label')) return decline('该属性尚无可验证的写入方式');
  if ('d' in values && !options.convertToPath && ev.node && ev.node.tag !== 'path') return decline('路径需要先转换几何类型');
  if ('opacity' in values && !(Number(values.opacity) >= 0 && Number(values.opacity) <= 1)) return decline('透明度必须在 0 和 1 之间');
  const {files,entry,binding} = ev;
  if (Object.hasOwn(values,'transform')) {
    if (cssTransformActive(ev)) return decline('CSS 控制此变换，请独立调整平移或编辑对应声明');
    if (!transformList(values.transform)) return decline('无效的 SVG 变换列表');
    try { if (ev.node?.svgParentMatrix) invertMatrix(ev.node.svgParentMatrix); }
    catch { return decline('父级矩阵不可逆，无法验证目标变换'); }
  }
  const matched = ev.node?.matchedStyles ?? {};
  const keys = [...Object.keys(values),...Object.keys(styles)];
  if (options.prependTransform) keys.push('transform');
  for (const key of keys) {
    if (ev.driven?.has(key)) return decline('当前属性由动画求值，请编辑对应的轨道或表达式');
    if (!Object.hasOwn(matched,key)) continue;
    if (['transform','d'].includes(key)) return decline('CSS 声明覆盖了该几何属性，需独立转换坐标或路径语法');
    if (Object.hasOwn(values,key)) {
      const value=values[key];
      if (typeof value==='string' && /[;{}]|!important/i.test(value)) return decline('无效的单个 CSS 声明值');
      styles[key]=value;
      values={...values};
      delete values[key];
    }
    if (matched[key]==='important' && styles[key]!=null) styles[key]=String(styles[key])+' !important';
  }
  const change={attributes:values,...options,styles};
  if ('d' in values || options.convertToPath) return planGeometry(ev,change);
  return planAttributes({files,entry,binding,...change});
}

const sameOrigin=(a,b)=>a && b && a.file===b.file && a.start===b.start && a.end===b.end;

// The translator establishes an integer domain with one self-closing result
// per iteration. A frame can invalidate that proof, never supply it by count.
function generatorEvidence(session,selected) {
  const {binding,scope,hint}=selected;
  if (!Number.isSafeInteger(binding?.iterationIndex) || !(binding.size>1) || binding.selector ||
      binding.invocation || binding.byKey || scope.kind==='unbound' || !hint?.origin) return;
  const {frame}=session;
  const members=new Map();
  for (const node of frame.byId.values()) {
    if (!sameOrigin(node?.hint?.origin,hint.origin)) continue;
    const ev=node===selected.node ? selected : evidence(session,{},node.id);
    const peer=ev.binding;
    if (!sameOrigin(peer,binding)) continue;
    if (!node.runtime || node.locked || peer.tag!==binding.tag || peer.size!==binding.size || peer.selector ||
        peer.invocation || peer.byKey || !Number.isSafeInteger(peer.iterationIndex) || members.has(peer.iterationIndex)) return;
    ev.driven=frameEffects(session).drivers.get(node.id);
    members.set(peer.iterationIndex,ev);
  }
  if (members.size!==binding.size) return;
  const consumers=Array.from({length:binding.size},(_,i)=>members.get(i));
  if (consumers.includes(undefined)) return;
  return {binding:{...binding,generator:true},consumers};
}

const generatorActions=new Set(['property.set','edit.transform','layer.compositing','vector.setAppearance']);
// Local operations use the actual return/call evidence. A separately requested
// definition edit can only address the traced declaration, never an ID lookup.
function scope(ev, frame) {
  const local=!!ev?.binding;
  const shared=!local && !!ev?.definition;
  const generatorObjects=ev.generator?.consumers.map(peer=>peer.node.id);
  const owners=ev.references?.owners??(shared ? [...(frame?.byId?.values()??[])].filter(n=>sameOrigin(n?.hint?.origin,ev.hint?.origin)).map(n=>n.id) : [ev.layerId]);
  return {
    scopeKind:local?'instance':shared?'definition':'unmapped',
    canLocal:local,canGenerator:!!generatorObjects,generatorObjects,canGlobal:shared,requiresChoice:shared,
    affectedObjects:owners,affectedIntervals:local && ev.binding.window ? [ev.binding.window] : [],
    callsiteFile:ev.binding?.file,definitionFile:ev.definition?.file,
    reason:ev.references?.reason??ev.scope?.reason??(shared?'无法隔离此调用，修改源定义会影响使用它的所有实例和场景。':local?undefined:'当前节点仅支持运行时预览')
  };
}

function transform(ev,params) {
  if (!ev?.binding) return decline('尚未证明独立的变换范围');
  const {binding,files,node}=ev;
  if (binding.html) return planHTMLStyle(ev,{transform:'none'},params.delta ?? {});
  const {file,start,end}=binding;
  const source=files[file];
  if (typeof source!=='string' || !Number.isSafeInteger(start) || !Number.isSafeInteger(end) ||
      start<0 || end<=start || end>source.length) return decline('目标变换的源码范围已失效');
  const open=binding.kind==='tag' ? source.slice(start,end) : null;
  if (open!=null && (open.match(/^<([\w:-]+)/)?.[1]!==binding.tag ||
      layer.findOpeningTagEnd(source,start)?.openEnd!==end)) return decline('无法验证完整的目标开标签');

  let projected;
  try {
    projected=projectTransform({...params,parentWorldMatrix:node?.svgParentMatrix??params.parentWorldMatrix});
  } catch { return decline('父级矩阵不可逆或变换参数无效'); }
  const {matrix,scaleX,scaleY,dRotDeg}=projected;
  const serialize=separator=>'matrix('+matrix.map(v=>Number(v.toPrecision(15))).join(separator)+')';
  if (matrix.every((v,i)=>v===[1,0,0,1,0,0][i])) return decline('没有变换增量');

  // A CSS transform overrides the SVG attribute. Retain the original CSS units
  // and compensate the transform origin before composing the local delta.
  const authored=open && layer.readAttrRawValue(open,'style');
  const style=binding.attributes?.style ?? authored;
  if (ev.driven?.has('transform') || node?.matchedStyles?.transform) {
    // An independent CSS translate can preserve a stylesheet or a running
    // transform. Avoid copying any inline state contributed by runtime code.
    if (open && (authored ?? '')===(node?.svgAttrs?.style ?? '') && !authored?.includes('$'+'{')) {
      let css;
      try { css=parseCSS(authored ?? ''); } catch { return decline('无法解析目标的内联样式'); }
      const displacement=independentTranslation(ev,css,matrix);
      if (displacement) {
        const plan=attributes(ev,{}, {styles:{translate:displacement.value}});
        if (plan.ok) for (const edit of plan.edits) edit.styleProperty='translate';
        return plan;
      }
    }
    return decline('无法与当前 CSS 或动画变换安全组合，请修改其轨道或表达式');
  }
  if (style && /transform/i.test(style)) {
    let declarations;
    try { declarations=parseCSS(style).nodes.filter(n=>n.type==='decl'); }
    catch { return decline('无法解析目标的内联变换'); }
    const get=key=>declarations.find(n=>n.prop.toLowerCase()===key)?.value;
    const css=get('transform');
    if (css) {
      if (dRotDeg || scaleX!==1 || scaleY!==1) {
        const origin=node?.computedStyles?.['transform-origin'] ?? get('transform-origin') ?? '0px 0px';
        const box=node?.computedStyles?.['transform-box'] ?? get('transform-box') ?? 'view-box';
        const pair=origin.match(/^([-+.\d]+)px\s+([-+.\d]+)px$/);
        if (box!=='view-box' || !pair || !pair.slice(1).every(v=>Number.isFinite(Number(v))))
          return decline('无法验证 CSS 变换原点的坐标空间');
        const x=Number(pair[1]), y=Number(pair[2]);
        const point=applyPoint(matrix,{x,y});
        matrix[4]=point.x-x;
        matrix[5]=point.y-y;
      }
      const value=serialize(', ')+(css==='none'?'':' '+css);
      return attributes(ev,{}, {styles:{transform:value}});
    }
  }

  if (open && !binding.window) {
    const attrs=layer.readOpeningTagAttributes(open).filter(a=>a.name==='transform');
    if (attrs.length>1) return decline('存在重复的变换属性');
    const attr=attrs[0];
    const composed=binding.quote && source.includes('__svgEdit(') &&
      layer.syntaxAt(layer.parseModuleSource(source),start).some(n=>n.callee?.name==='__svgEdit');
    if (attr?.quote && !composed) {
      const from=start+attr.valueStart, to=start+attr.valueEnd;
      const before=source.slice(from,to);
      let after;
      try { after=patchTransform(before,projected); }
      catch { return decline('原变换表达式或计算结果无效'); }
      if (after!=null && after!==before)
        return {ok:true,edits:[{file,start:from,end:to,before,after}]};
    }
  }
  return attributes(ev,{}, {prependTransform:serialize(' ')});
}

function capabilities(ev, descriptor, realTrack, firstValue, trial) {
  const operative = ev?.node?.runtime ?? !!ev?.binding;
  const key = descriptor.propertyKey;
  const html=ev?.html || ev?.binding?.html;
  const supported=html ? htmlProperties.has(key) && !layoutIssue(ev,key) &&
    (key!=='transform' || ev.node?.svgParentMatrix?.length===6) :
    !ev.previewProperties || !Object.hasOwn(geometryTargets,key) || geometryTargets[key].includes(ev.node?.tag);
  const runtime = operative && supported && (!ev.previewProperties || ev.previewProperties.has(key));
  const sample=html && ['width','height','left','top','border-radius'].includes(key) ?
    '1px' : descriptor.currentValue || (key==='opacity'?'1':'0');
  const value=key==='transform' && !html ? 'translate(1 0)' : sample;
  const plan=trial??((method,params)=>operations.get(method).plan({...params,evidence:ev}));
  const probe=plan('property.set',{key,value});
  const generator=ev.generator && plan('property.set',{key,value,scope:'generator'});
  let relative;
  if (key==='transform' && operative && !ev.preview && (ev.binding || ev.definition)) {
    const allowed=delta=>plan('edit.transform',{delta,scope:ev.binding?'local':'global'}).ok;
    relative={
      translate:allowed({dx:1}),
      scale:allowed({scaleX:1.1,scaleY:1.1}),
      rotate:allowed({dRotDeg:1}),
      shared:!ev.binding
    };
  }
  const editTrack = !!(operative && realTrack?.editable && !ev?.preview);
  const modify = !!operative && !!probe.ok;
  const createTrack = !!(operative && typeof firstValue==='string' && firstValue);
  const additiveTransform = !html && key === 'transform' && (createTrack || !!realTrack?.additiveTransform);
  const confirmShared = !!realTrack?.shared || !!ev?.definition;
  const persist=!!(modify || createTrack || editTrack || relative?.translate || relative?.scale || relative?.rotate);
  return {runtime,modify,createTrack,editTrack,persist,confirmShared,additiveTransform,relative,
    ...(generator?.ok ? {generatorObjects:generator.scopeInfo.generatorObjects} : {}),
    ...(createTrack ? {firstValue} : {})};
}

const appearanceFields={
  fill:'fill',stroke:'stroke',strokeWidth:'stroke-width',fillOpacity:'fill-opacity',strokeOpacity:'stroke-opacity',
  strokeLineCap:'stroke-linecap',strokeLineJoin:'stroke-linejoin',strokeDashArray:'stroke-dasharray',
  strokeDashOffset:'stroke-dashoffset',fillRule:'fill-rule',filter:'filter',opacity:'opacity'
};
const geometry=['x','y','cx','cy','r','rx','ry','width','height','x1','y1','x2','y2','points','d'];

function changedProperties(method,command) {
  switch (method) {
    case 'timeline.edit': return ['timing'];
    case 'edit.transform': return ['transform'];
    case 'layer.rename': return ['data-label','aria-label'];
    case 'vector.replacePath': return command.convertToPath ? geometry : ['d'];
    // Use the same field order as appearance(). Swift can encode identical
    // dictionaries in a different order between inspection and commit.
    case 'vector.setAppearance': return Object.entries(appearanceFields)
      .filter(([key])=>Object.hasOwn(command.appearance??{},key)).map(([,name])=>name);
    case 'layer.compositing':
      return [['opacity','opacity'],['blendMode','mix-blend-mode'],['maskRef','mask'],['clipPathRef','clip-path']]
        .filter(([field])=>command[field]!==undefined).map(([,name])=>name);
    case 'edit.literal':
    case 'property.set': return [command.key];
    case 'property.editExpression':
    case 'animation.editKeyframe': return [command.propertyKey];
    default: return [];
  }
}

function appearance(ev,style) {
  const values = Object.fromEntries(Object.entries(appearanceFields).filter(([k])=>Object.hasOwn(style,k))
    .map(([k,name])=>[name,style[k]]));
  return attributes(ev,values);
}

function compositing(ev,{opacity,blendMode,maskRef,clipPathRef}) {
  const values={};
  if (opacity!=null) values.opacity=opacity;
  const reference=value=>value ? (value.startsWith('url(')?value:'url(#'+value.replace(/^#/,'')+')') : null;
  if (maskRef!==undefined) values.mask=reference(maskRef);
  if (clipPathRef!==undefined) values['clip-path']=reference(clipPathRef);
  if (blendMode!=null) values['mix-blend-mode']=blendMode;
  return attributes(ev,values);
}

function inspectLayerProperties(context) {
  if (context.evidence?.node?.three) return three.properties(context);
  const {files,entry,model,graph,frame,acorn,postcss,evidence,layerId,permanentId}=context;
  const animResult=context.animations ?? inspectAnimations({files,entry,frame,model,graph,acorn});
  const expressionFacts=propertyEvidence({...context,animResult});
  const {watchedProps,describeProperty,span,tracksForLayer,objPerm,html}=expressionFacts;
  const descriptors = [];
  // Inspection and authoring use the same planner. Cache the entry clock, source
  // span and track store only for this immutable inspection of a single target.
  const preview = {tracks:animResult.rawTracks,span};
  const trial=(method,params)=>{
    const input={layerId,permanentId,evidence,sourceHint:evidence.binding,...params};
    return planBound(method,input,{...input,files,entry,frame,model,acorn,postcss,
      animations:animResult,preview,expressionFacts,probeExpression:method==='property.editExpression'});
  };
  for (const prop of watchedProps) {
    const {key,valueType}=prop;
    if (context.onlyKeys && !context.onlyKeys.has(key)) continue;
    const facts=describeProperty(prop);
    if (!facts) continue;
    const {descriptor,effect,candidates,realTrack}=facts;
    if (evidence) {
      const value = key === 'transform' ? (html ? descriptor.currentValue || 'none' : 'translate(0 0)') :
        descriptor.currentValue || (key === 'opacity' ? '1' : '');
      const firstPlan = value !== '' && trial('animation.editKeyframe',{
        propertyKey:key,time:frame?.time ?? 0,valueType,value,action:'upsert',newTrack:true
      });
      const caps = capabilities(evidence,descriptor,realTrack,firstPlan?.ok ? value : undefined,trial);
      if (candidates.length>1) {
        caps.editTrack=candidates.some(t=>t.editable);
        caps.confirmShared=candidates.some(t=>t.shared);
        descriptor.canExpressionWrite=false;
        descriptor.reason='同一属性有多个动画，请在时间轴中选择轨道';
      }
      descriptor.canDirectWrite = descriptor.canDirectWrite && (caps.modify || caps.editTrack);
      if (evidence.references) {
        descriptor.scopeKind='definition';
        descriptor.affectedInstances=evidence.references.owners;
        descriptor.reason=evidence.references.reason??'修改定义会影响全部引用实例，请先确认范围';
        caps.confirmShared=!!evidence.definition;
      }
      if (evidence.binding) {
        descriptor.scopeKind = 'instance';
        if (caps.modify && !effect) descriptor.reason = null;
      }
      if (realTrack?.shared && frame) {
        const info=effectScope(realTrack,animResult.rawTracks,frame,evidence.references && scope(evidence,frame));
        descriptor.scopeKind='definition';
        descriptor.affectedInstances=info.affectedObjects;
        descriptor.reason=info.reason;
        caps.confirmShared=info.canGlobal;
        caps.editTrack=info.canGlobal && realTrack.editable;
      }
      if (descriptor.canExpressionWrite && evidence.node) {
        const {file,start,end}=descriptor.sourceLocation;
        const expected=files[file]?.slice(start,end);
        const probe=trial('property.editExpression',{propertyKey:key,file,start,end,expected,replacement:expected});
        descriptor.canExpressionWrite=!!(probe.ok || probe.needsScopeConfirmation);
        if (probe.scopeInfo?.requiresChoice) {
          caps.confirmShared=probe.scopeInfo.canGlobal;
          descriptor.affectedInstances=probe.scopeInfo.affectedObjects;
          descriptor.reason=probe.scopeInfo.reason;
        }
      }
      caps.persist=!!(caps.modify || caps.createTrack || caps.editTrack || descriptor.canExpressionWrite ||
        caps.relative?.translate || caps.relative?.scale || caps.relative?.rotate);
      if (evidence.node?.locked) {
        for (const key of ['runtime','modify','createTrack','editTrack','persist','confirmShared','additiveTransform']) caps[key]=false;
        delete caps.relative;
        delete caps.firstValue;
        descriptor.canDirectWrite=descriptor.canExpressionWrite=false;
        descriptor.reason='目标或其父图层已锁定';
      }
      descriptor.capabilities = caps;
      if ((html || key === 'transform') && firstPlan?.reason) descriptor.reason=firstPlan.reason;
    }
    descriptors.push(descriptor);
  }

  return { layerId, objectPermanentId: objPerm, properties: descriptors, tracks: tracksForLayer.map(toWireTrack), defs: animResult.defs };
}

function planEditAnimationKeyframe({ files, entry, model, acorn, postcss, preview, payload = {} }) {
  // A preset addresses the existing adjacent intervals of each selected stop.
  // A handle drag is explicit and must fail when that side is absent.
  const preset=payload.action==='setPreset';
  if (preset && (!payload.inInterp || payload.outInterp!==payload.inInterp))
    return {ok:false,reason:'预设需要同时指定相同的入段和出段插值'};
  payload={...payload,adjacentPreset:preset,...(preset?{action:'setEase'}:{})};
  const {
    action = 'upsert', // upsert | create | update | move | copy | delete | setEase | batchMove | timeReverse
    layerId,
    permanentId = null,
    layerLabel = null,
    propertyKey,
    valueType: requestedValueType,
    keyframeId,
    keyframeIds = [],
    time,
    value,
    normalizedKeyValues = null, // Optional array of {id, t, v} normalized by PathMorphEngine for path morph consistency
    sourceHint
  } = payload;

  if (payload.evidence?.scope?.kind==='unbound' && payload.scope!=='global')
    return {ok:false,reason:payload.evidence.scope.reason};
  const issue=selectionIssue(payload);
  if (issue) return {ok:false,reason:issue};
  if (!layerId || !propertyKey) {
    return { ok: false, reason: '缺少目标图层 ID 或属性名称' };
  }

  if (['move','copy'].includes(action) && !Number.isFinite(time))
    return {ok:false,reason:'移动或复制关键帧需要明确的目标时间'};
  if (action === 'update' && !keyframeId && !keyframeIds.length && payload.keyframeIndex == null && time == null)
    return {ok:false,reason:'更新关键帧需要明确的目标'};

  const evidence = payload.evidence;
  const resolved = evidence?.binding;
  const bound=preview?.tracks??payload.frame?.animations?.rawTracks;
  const tracks=bound?.filter(t=>t.layerId===layerId && t.propertyKey===propertyKey);
  let mechanism=payload.mechanism;
  if (mechanism && !['svgSMIL','cssKeyframes','waapi','jsKeyframes'].includes(mechanism) ||
      mechanism==='jsKeyframes' && !/\.m?js$/i.test(entry))
    return {ok:false,reason:'所选动画机制与目标源文件不匹配'};
  if (payload.newTrack && tracks?.length)
    return {ok:false,reason:'该属性已有动画，请选择已有轨道'};
  if (!mechanism && tracks?.length===1) mechanism=tracks[0].mechanism;
  if (tracks?.length>1 && !payload.sourceLocation && !payload.trackId)
    return {ok:false,reason:'该属性有多个效果，请指定轨道'};
  if (payload.trackId && bound) {
    const chosen=tracks.find(t=>t.id===payload.trackId);
    if (!chosen || mechanism && chosen.mechanism!==mechanism ||
        payload.sourceLocation && ['file','start','end'].some(key=>chosen.sourceLocation[key]!==payload.sourceLocation[key]))
      return {ok:false,reason:'选择的动画效果或来源已经改变'};
    mechanism=chosen.mechanism;
    payload={...payload,sourceLocation:chosen.sourceLocation};
  }
  if (propertyKey==='opacity' && value!=null && !(Number(value)>=0 && Number(value)<=1))
    return {ok:false,reason:'透明度必须在 0 和 1 之间'};
  const html = htmlTarget(evidence);
  if (html) {
    if (mechanism && !['waapi','cssKeyframes'].includes(mechanism))
      return {ok:false,reason:'HTML 元素需要原生 CSS 或 Web Animations 轨道'};
    const issue=htmlAnimationIssue(evidence,propertyKey);
    if (issue) return {ok:false,reason:issue};
    if (value!=null && ['upsert','create','update'].includes(action) && htmlProperties.has(propertyKey)) {
      const normalized=normalizeHTMLValue(propertyKey,value);
      if (normalized==null) return {ok:false,reason:'关键帧需要有效的 CSS 值和单位'};
      payload={...payload,value:normalized};
    }
  }

  // Edit native source tracks before considering a new overlay.
  if (mechanism === 'svgSMIL') {
    return planEditSmilKeyframe({ files, payload, preview });
  }

  if (mechanism === 'cssKeyframes') {
    return planEditCssKeyframe({ files, payload, model, postcss });
  }

  if (mechanism === 'waapi' && (!html || payload.sourceLocation)) return planEditWaapiKeyframe({ files, payload, acorn });
  if ((!mechanism || html && mechanism==='waapi') && !preview) {
    const animations = findWaapiAnimations(files, acorn, payload.frame).filter(anim => anim.layerId === layerId);
    if (animations.some(anim => anim.propMap.has(propertyKey))) return planEditWaapiKeyframe({ files, payload, acorn, animations });
    if (!mechanism && extractCssKeyframeTracks(files,payload.frame).some(t=>t.layerId===layerId && t.propertyKey===propertyKey))
      return planEditCssKeyframe({files,payload,model,postcss});
  }

  if (['upsert','create'].includes(action)) {
    if (!supportsAnimationProperty(propertyKey,resolved?.tag,html))
      return {ok:false,reason:'该属性没有适用于目标元素的动画写入方式'};
    if (!Number.isFinite(time) || time < 0 || value == null || !String(value).trim())
      return {ok:false,reason:'创建关键帧需要有效的时间和值'};
  }
  if (html) return planInsertHTML(payload,preview);
  const valueType = requestedValueType || inferValueType(propertyKey, value);
  if (valueType === 'scalar' && value != null && !Number.isFinite(Number(value)))
    return {ok:false,reason:'关键帧数值无效'};
  if (resolved?.kind==='dom' || /\.(html?|svg)$/i.test(entry)) {
    return planEditSmilKeyframe({files,payload,preview});
  }
  return planJSAnimation({files,entry,payload,preview,valueType});
}

// An animation definition may have owners unrelated to the selected
// drawing's call site. Membership follows this declaration and property.
const effectOwners=new WeakMap();
function effectScope(track,tracks,frame,base) {
  const key=t=>t.sourceLocation && JSON.stringify([t.mechanism,t.propertyKey,t.sourceLocation.file,
    t.sourceLocation.start,t.sourceLocation.end]);
  if (!effectOwners.has(tracks)) {
    const groups=new Map();
    for (const t of tracks) if (t.sourceLocation) {
      const id=key(t);
      if (!groups.has(id)) groups.set(id,new Set());
      groups.get(id).add(t.layerId);
      for (const owner of t.consumers??[]) groups.get(id).add(owner);
    }
    effectOwners.set(tracks,groups);
  }
  const owners=new Set(effectOwners.get(tracks).get(key(track)));
  owners.add(track.layerId);
  if (base?.requiresChoice) for (const id of base.affectedObjects) owners.add(id);
  const shared=!!track.shared || owners.size>1 || !!base?.requiresChoice;
  const locked=[...owners].some(id=>frame?.byId?.get(id)?.locked);
  return {...base,scopeKind:shared?'definition':'instance',canLocal:!shared && !locked,canGlobal:shared && !locked,
    canGenerator:false,generatorObjects:undefined,requiresChoice:shared,definitionFile:track.sourceLocation?.file,
    affectedObjects:[...owners],reason:locked?'该动画的使用者已锁定':
      shared?'修改此动画定义会影响所有使用它的实例。':undefined};
}

function selectedEffect(input,tracks) {
  const matches=tracks.filter(t=>t.layerId===input.layerId && t.propertyKey===input.propertyKey &&
    (!input.trackId || t.id===input.trackId) && (!input.mechanism || input.mechanism===t.mechanism) &&
    (!input.sourceLocation || sameOrigin(t.sourceLocation,input.sourceLocation)));
  return matches.length===1 ? matches[0] : undefined;
}

function frameEffects(session) {
  const {frame,project}=session;
  if (frame?.animations) return frame.animations;
  const {files,model}=project.workspace;
  const effects=inspectAnimations({frame,files,model,graph:model?.sourceGraph,entry:project.entry,acorn});
  if (frame) {
    frame.animations=effects;
    for (const [index,track] of effects.rawTracks.entries()) {
      const node=frame.byId.get(track.layerId);
      const wire=effects.tracks[index];
      if (!node?.runtime || frame.preview) { wire.editable=track.editable=false; continue; }
      const ev=evidence(session,{},node.id);
      ev.driven=effects.drivers.get(node.id);
      const info=effectScope(track,effects.rawTracks,frame,ev.references && scope(ev,frame));
      track.shared=wire.shared=info.requiresChoice;
      // Resolve the real stop ID and source range, including cascades and
      // reference users. Adapter evidence alone cannot grant a write.
      const key=track.keyframes?.[0];
      if (!key || !track.editable) { wire.editable=false; continue; }
      const input={layerId:node.id,permanentId:node.permanentId,propertyKey:track.propertyKey,
        action:'update',trackId:track.id,keyframeId:key.id,value:key.rawValue,valueType:track.valueType,
        evidence:ev,scope:info.requiresChoice?'global':'local'};
      const plan=planBound('animation.editKeyframe',input,{...input,frame,files,model,entry:project.entry,
        acorn,postcss,animations:effects,preview:{tracks:effects.rawTracks}});
      wire.editable=!!plan.ok;
      track.editable=wire.editable;
    }
  }
  return effects;
}

// Literal edits select an authored range, not the current layer. Resolve the
// range to all its consumers here, including users of an SVG definition.
const literalIndexes=new WeakMap();
function literalIndex(session) {
  const {project}=session;
  const {files,model}=project.workspace;
  let index=literalIndexes.get(model);
  if (!index || index.files!==files || index.entry!==project.entry) {
    const objects=new Map(model.objects.map(o=>[o.id,o]));
    const graph=referenceGraph(files,project.entry);
    const fields=new Map();
    for (const field of model.properties) {
      const targets=field.targets.map(id=>objects.get(id)).filter(Boolean);
      const refs=targets.map(o=>affectedOwners({hint:{origin:o},layerId:o.id},graph)).filter(Boolean);
      fields.set(field,{targets,refs,shared:!!field.confirmShared || refs.length>0});
    }
    index={fields,files,entry:project.entry};
    literalIndexes.set(model,index);
  }
  return index.fields;
}

function literalCommand(session,input) {
  const {frame}=session;
  const {files,model}=session.project.workspace;
  const {file,start,end,expected}=input;
  const fields=model?.properties.filter(p=>p.file===file && p.start===start && p.end===end);
  if (fields?.length!==1 || expected!==fields[0].value || expected!==files[file]?.slice(start,end))
    reject('STALE_MAPPING','源码字面量或绑定已变化，请重新选择');
  if (frame?.scope?.kind==='window') reject('UNBOUND_SCOPE','源码字面量无法限制在局部时间内');
  const field=fields[0];
  const {targets,refs,shared}=literalIndex(session).get(field);
  const consumers=[],owners=new Set();
  let requiresChoice=shared || frame?.scope?.kind==='window';
  if (session.requiresFrame && !frame || frame?.preview) reject('STALE_MAPPING','请等待当前画面完成重新绑定');
  if (frame?.scope?.kind==='unbound') reject('UNBOUND_SCOPE',frame.scope.reason);
  for (const ref of refs) if (ref.unknown) reject('UNBOUND_SCOPE',ref.reason);
  if (!frame) {
    for (const id of field.targets) owners.add(id);
    for (const ref of refs) for (const id of ref.owners) owners.add(id);
  } else {
    for (const item of targets) {
      const matches=[...frame.byId.values()].filter(n=>n?.hint?.origin.file===item.file && n.hint.origin.start===item.start);
      if (!matches.length) owners.add(item.id);
      for (const node of matches) {
        const ev=evidence(session,{},node.id);
        if (!node.runtime) reject('STALE_MAPPING','属性对应的节点不可操作');
        if (ev.references?.unknown) reject('UNBOUND_SCOPE',ev.references.reason);
        if (!ev.binding || ev.binding.kind!=='tag' || ev.binding.window) requiresChoice=true;
        owners.add(node.id);
        for (const id of ev.references?.owners??[]) owners.add(id);
        consumers.push(ev);
      }
    }
    if (!consumers.length && !requiresChoice) reject('STALE_MAPPING','当前画面未命中属性的源码目标');
    if (owners.size>1) requiresChoice=true;
    for (const id of owners) if (frame.byId.get(id)?.locked) reject('LOCKED','共享属性包含锁定的实例');
  }
  if (requiresChoice && input.scope!=='global') reject('SHARED_SCOPE_REQUIRED','此源码值可能影响多个实例或时刻，请确认全部引用范围');
  const scopeInfo={scopeKind:requiresChoice?'definition':'instance',canLocal:!requiresChoice,
    canGlobal:requiresChoice,canGenerator:false,requiresChoice,definitionFile:file,
    affectedObjects:[...owners],affectedIntervals:[]};
  const key=field.name.replace(/^gsap\./,'');
  return {...input,field,key,value:input.replacement,evidence:consumers[0],consumers,scopeInfo};
}

// Select the declaration independently of a local result override. A write
// to an expression inside a helper can affect every call to the helper.
function expression(context,input) {
  const {files,model,frame,evidence:ev,animations}=context;
  const {file,start,end,replacement,expected,propertyKey:key}=input;
  const facts=context.expressionFacts??propertyEvidence({...context,animResult:animations});
  const field=facts.watchedProps.find(p=>p.key===key);
  const {descriptor,tween}=field && facts.describeProperty(field) || {};
  const span=descriptor?.sourceLocation, kind=descriptor?.expressionKind;
  const mismatch=()=>({ok:false,reason:'表达式与当前实例的属性来源不匹配'});
  if (!descriptor?.canExpressionWrite || !span || span.file!==file ||
      !ev?.node?.runtime || !frame || frame.preview || ev.node.locked) return mismatch();
  const operand=descriptor.calculation && operandEdit(descriptor,input);
  if (!operand && (span.start!==start || span.end!==end)) return mismatch();
  if (expected!==files[file]?.slice(start,end) || typeof replacement!=='string' || !replacement.trim())
    return {ok:false,reason:'表达式已变化或为空，请刷新后重试'};
  const direct=ev.binding?.kind==='tag' && !ev.binding.window && !facts.generator;
  if (kind==='attribute') {
    if (!direct || input.scope==='global') return mismatch();
    input.attributeValue=replacement;
    return attributes(ev,{[key]:replacement});
  }
  let shared=false;
  const consumers=new Set([ev.node]), owners=new Set([ev.node.id]);
  if (kind==='parameter') {
    const parameter=tween?.find(p=>p.file===file && p.start===start && p.end===end && p.kind==='parameter');
    if (!parameter || !ev.binding || !parameter.objectId || parameter.objectId!==ev.node.domId) return mismatch();
    for (const node of frame.byId.values()) if (node?.domId && parameter.targets?.includes(node.domId)) consumers.add(node);
    shared=!!parameter.confirmShared || parameter.targets?.length>1;
    try { validateReplacement(parameter,replacement); }
    catch (error) { return {ok:false,reason:error.message}; }
  } else if (ev.binding?.kind!=='dom') {
    const origin=ev.hint?.origin;
    const consumer=kind==='localScalar'?descriptor.definitionLocation:span;
    if (!origin || origin.dom || origin.convertedFrom || origin.file!==file || !/\.m?js$/i.test(file) ||
        !consumer || consumer.file!==file || origin.start>consumer.start || facts.span?.openStart!==origin.start ||
        !(consumer.end<=facts.span.openEnd) || kind==='localScalar' && !direct) return mismatch();
    shared=!direct || facts.shared;
    for (const node of frame.byId.values()) if (sameOrigin(node?.hint?.origin,origin)) consumers.add(node);
  }
  let issue;
  for (const node of consumers) {
    owners.add(node.id);
    const refs=affectedOwners({layerId:node.id,hint:node.hint},frame.references);
    if (refs?.unknown) issue=refs.reason;
    for (const peer of refs?.owners??[]) owners.add(peer);
  }
  if ([...owners].some(id=>frame.byId.get(id)?.locked)) issue='源表达式的使用者已锁定';
  shared ||= owners.size>1;
  const reason=issue??(shared?'源表达式可能被多个实例调用，修改前请确认全部使用者':undefined);
  const scopeInfo={scopeKind:shared?'definition':'instance',canLocal:!shared&&!issue,canGlobal:shared&&!issue,
    requiresChoice:shared,canGenerator:false,affectedObjects:[...owners],definitionFile:file,reason,
    affectedIntervals:[]};
  if (issue || shared && input.scope!=='global') return {ok:false,needsScopeConfirmation:!issue,scopeInfo,reason};
  if (!shared && input.scope==='global') return mismatch();
  if (context.probeExpression) return {ok:true,scopeInfo};
  input.consumers=[...consumers].map(node=>node===ev.node ? ev : {node,hint:node.hint,layerId:node.id});
  if (operand) return {ok:true,edits:[operand],scopeInfo};
  return {...planExpression({files,file,start,end,replacement,expected,template:kind==='template'}),scopeInfo};
}

function importSVG(ctx) {
  const assets=Object.entries(ctx.resources??{}).map(([file,encoded])=>{
    if (!/^assets\/svg-[\w-]+\.(png|jpeg|jpg|webp|gif)$/.test(file) || ctx.existingAssets.includes(file) ||
        !ctx.markup.includes(file) || typeof encoded!=='string') throw Error('Invalid SVG dependency');
    const bytes=Buffer.from(encoded,'base64');
    if (!bytes.length || bytes.toString('base64')!==encoded) throw Error('Invalid SVG resource bytes');
    return [file,bytes];
  });
  return {...vector.planImportSVG(ctx),assets,layerId:ctx.groupId};
}

function importMedia(ctx,audio) {
  const plan=audio ? planImportAudioAsset(ctx) : planImportImageAsset(ctx);
  if (!plan.ok) return plan;
  const {assetRelPath:assetPath,bytes,fileName,width,height}=plan;
  return {...plan,assets:[[assetPath,bytes]],audioAssetPath:audio?assetPath:undefined,
    response:{assetPath,fileName,width,height}};
}

function reorderShots(ctx) {
  if (!ctx.frame || ctx.frame.preview || ctx.frame.scope?.kind==='unbound') return decline('分镜表与播放画面尚未完成绑定');
  const plan=planReorderShots({...ctx,shots:ctx.authorCues});
  return {...plan,response:{shotIds:ctx.shotIds,shots:plan.shots},failure:{shotIds:ctx.shotIds??[],shots:[]}};
}

// The method table also declares how to obtain the intended targets and
// whether a transaction is required. No other dispatcher classifies edits.
const operations=new Map(Object.entries({
  'property.inspect':{read:true,plan:c=>({read:inspectLayerProperties(c)})},
  'property.calculate':{read:true,plan:c=>{
    const result=inspectLayerProperties({...c,onlyKeys:new Set([c.propertyKey])});
    const property=result.properties.find(p=>p.propertyKey===c.propertyKey);
    const read=property && property.expressionText===c.expected && property.calculation?.preview?.(c.values);
    if (!read) reject('STALE_MAPPING','表达式、操作数或当前时钟无法核实');
    return {read};
  }},
  'edit.scope':{read:true,plan:c=>({read:scope(c.evidence,c.frame)})},
  'animation.inspect':{read:true,document:true,live:true,plan:animationInspection},
  'animation.sample':{read:true,plan:sampleEffect},
  'property.set':{plan:c=>attributes(c.evidence,{[c.key]:c.value})},
  'property.editExpression':{plan:expression},
  'edit.transform':{plan:c=>transform(c.evidence,c)},
  'edit.literal':{document:true,plan:c=>({...planExpression(c),scopeInfo:c.scopeInfo})},
  'layer.rename':{plan:c=>String(c.newLabel??'').trim() ?
    attributes(c.evidence,{'data-label':c.newLabel.trim()}) : decline('图层名称不能为空')},
  'layer.compositing':{plan:c=>compositing(c.evidence,c)},
  'vector.setAppearance':{svg:true,plan:c=>appearance(c.evidence,c.appearance)},
  'vector.replacePath':{svg:true,plan:c=>attributes(c.evidence,{d:c.pathD},{convertToPath:c.convertToPath,pathBasis:c.pathBasis})},
  'animation.editKeyframe':{plan:c=>{
    let selectionTimes=[];
    const payload={...c,onSelection:times=>{ selectionTimes=times; }};
    const plan=planEditAnimationKeyframe({files:c.files,model:c.model,entry:c.entry,acorn,postcss,preview:c.preview,payload});
    if (!plan.ok) return plan;
    return {...plan,response:{...plan.response,selectionTimes}};
  }},
  'layer.delete':{structure:true,list:'layerIds',plan:layer.planDeleteLayers},
  'layer.duplicate':{structure:true,list:'layerIds',plan:layer.planDuplicateLayers},
  'layer.group':{structure:true,list:'layerIds',svg:true,plan:layer.planGroupLayers},
  'layer.ungroup':{structure:true,key:'groupId',svg:true,plan:layer.planUngroupLayer},
  'layer.reorder':{structure:true,plan:layer.planReorderLayer},
  'vector.booleanOp':{structure:true,list:'sourceIds',svg:true,plan:vector.planBooleanOp},
  'layer.create':{insert:true,plan:c=>({...layer.planCreateLayer(c),layerId:c.layerId})},
  'vector.createShape':{insert:true,plan:vector.planCreateVectorShape},
  'vector.importSVG':{insert:true,plan:importSVG},
  'asset.preview':{document:true,read:true,plan:c=>({read:library.preview(c)})},
  'asset.detail':{document:true,read:true,plan:c=>({read:library.detail(c)})},
  'asset.configure':{plan:library.planArguments},
  'asset.place':{insert:true,plan:library.planPlace},
  'asset.catalog':{document:true,read:true,plan:c=>({read:library.catalog(c)})},
  'asset.add':{document:true,plan:library.planAdd},
  'asset.extract':{document:true,read:true,plan:c=>({read:library.portable(c)})},
  'asset.importImage':{insert:true,plan:c=>importMedia(c,false)},
  'asset.importAudio':{document:true,plan:c=>importMedia(c,true)},
  'timeline.edit':{document:true,live:true,plan:planPlacement},
  'timeline.reorderShots':{document:true,plan:reorderShots}
}));
function isMutation(method) {
  const action=operations.get(method);
  return !!action && !action.read;
}

function reject(code,message) { throw Object.assign(Error(message),{code}); }
function command(session,method,params) {
  const action=operations.get(method);
  const frame=session.frame;
  const result={...params,sourceHints:Object.create(null),structureTargets:undefined,evidence:undefined,
    consumers:undefined,expressionFacts:undefined,probeExpression:false,scopeInfo:undefined};
  if (method==='edit.literal') return literalCommand(session,result);
  if (action.document && !action.live) return result;
  if (session.requiresFrame && !frame) reject('STALE_MAPPING','尚未取得当前画面');
  if (action.document) return result;
  if (frame?.preview && method==='animation.editKeyframe') reject('STALE_MAPPING','当前是结构预览，寻帧后可继续编辑源码');
  const ids=action.list ? params[action.list] : [];
  if (!Array.isArray(ids) || action.list && !ids.length || ids.some(id=>typeof id!=='string'||!id))
    reject('UNBOUND_STRUCTURE','批量操作需要完整的图层选择');
  const id=action.insert ? params.parentId??params.parentGroupId : action.list ? undefined :
    action.key ? params[action.key] : params.layerId??params.objectId;
  if (!id && !action.insert && !action.list) reject('STALE_MAPPING','缺少操作目标');
  if (action.insert && !id && frame) {
    if (frame.preview || !frame.rootHint || frame.rootHint.origin.html || frame.revision!==session.transactions.revision)
      reject('UNBOUND_STRUCTURE','尚未验证当前场景的插入位置');
    result.sourceHint=frame.rootHint;
  }
  if (frame && (action.structure || action.insert)) result.structureTargets=new Map();
  const effects=frame && frameEffects(session);
  const selected=new Set(),paths=[];
  for (const key of [id,...ids,method==='layer.reorder'&&params.targetParentId].filter(Boolean)) {
    const ev=evidence(session,params,key);
    if (ev.node && !ev.node.runtime && !action.read) reject('STALE_MAPPING','当前节点不可操作');
    if (ev.node?.locked && !action.read) reject('LOCKED','目标或其父图层已锁定');
    if (ev.html && (action.insert || action.svg)) reject('UNBOUND_STRUCTURE','HTML 元素不是 SVG 容器或图元');
    const identity=ev.node?.permanentId??key;
    if (selected.has(identity)) reject('UNBOUND_STRUCTURE','不可重复选择同一实例');
    selected.add(identity);
    const path=ev.node?.elementPath;
    if (action.list && path) {
      if (paths.some(p=>p.slice(0,path.length).every((n,i)=>n===path[i])))
        reject('UNBOUND_STRUCTURE','选区不可同时包含祖先和后代');
      paths.push(path);
    }
    if (ev.referenceSite && ['layer.delete','layer.duplicate'].includes(method)) ev.binding=ev.referenceSite;
    ev.driven=effects?.drivers.get(key);
    result.structureTargets?.set(key,ev);
    if (ev.binding?.kind==='tag') result.sourceHints[key]=ev.binding;
    if (key===id) {
      if (!ev.three && (method==='edit.scope' || generatorActions.has(method) || method==='property.inspect'))
        ev.generator=generatorEvidence(session,ev);
      result.evidence=ev;
      result.mapping=ev.mapping;
      result.permanentId=ev.node?.permanentId??params.permanentId;
      result.sourceHint=result.sourceHints[key]??ev.hint;
    }
  }
  if (params.scope==='generator' && !generatorActions.has(method)) reject('UNSUPPORTED_SCOPE','此操作没有生成规则编辑入口');
  if (params.scope!=null && !['generator','global','local'].includes(params.scope)) reject('UNSUPPORTED_SCOPE','未知的编辑范围');
  if (!frame && action.insert) result.sourceHint=sourceHint(session,params);
  if (action.insert && frame?.scope?.kind==='window') {
    if (!/\.m?js$/i.test(session.project.entry)) reject('UNBOUND_STRUCTURE','当前容器没有可证的局部时钟');
    result.sourceHint={...result.sourceHint,window:frame.scope.window};
  }
  if (result.structureTargets && frame.scope?.kind==='unbound') reject('UNBOUND_STRUCTURE',frame.scope.reason);
  return result;
}

function prepare(session,method,input) {
  const action=operations.get(method),{project,frame,authorCues}=session;
  const {files,model}=project.workspace;
  const ev=input.evidence;
  const context={...input,entry:project.entry,frame,authorCues,files,model,graph:model?.sourceGraph,acorn,postcss,preview:undefined,
    parentId:input.parentId??input.parentGroupId,existingAssets:[...(project.assetFiles??[]),...session.transactions.assets.keys()],
    pending:session.transactions.assets,diskResources:project.assets,
    liveHints:frame && [...frame.byId.values()].map(n=>n?.hint).filter(Boolean)};
  if (action.read && (!action.document || action.live) || method==='property.editExpression' || method==='animation.editKeyframe') context.animations=frameEffects(session);
  if (action.read) return action.plan({...context,session},input);
  if (action.document) return action.plan(context,input);
  if (ev?.three) return planBound(method,input,context);
  const structural=input.structureTargets?.size ? planInstanceStructure(session,method,input) : null;
  const order=input.structureTargets?.size ? paintOrder(session,method,input) : null;
  if (order && !order.ok) return order;
  const plan=structural?{...structural,scopeInfo:ev && scope(ev,frame)}:planBound(method,input,context);
  if (order && plan.ok) return {...plan,runtimeIds:order.runtimeIds,response:{...plan.response,paintOrder:order.order}};
  return plan;
}

// Inspection probes and submitted commands enter here with the same binding.
// Probes may reuse a parsed span, never a result from a different operation.
function planBound(method,input,context) {
  const {evidence:ev,frame}=context;
  const action=operations.get(method);
  if (ev?.three) {
    if (method==='asset.place') return require('./three-assets.cjs').plan(context);
    if (method==='property.set') return three.property(context);
    if (method==='animation.editKeyframe') return require('./three-motion.cjs').plan(context);
    return {ok:false,reason:'请选择已验证的三维对象属性或动画'};
  }
  let info=ev && scope(ev,frame);
  if (ev?.node?.locked) return {ok:false,scopeInfo:info,reason:'目标或其父图层已锁定'};
  const effect=method==='animation.editKeyframe' && selectedEffect(input,context.animations.rawTracks);
  if (effect && info) {
    info=effectScope(effect,context.animations.rawTracks,frame,ev.references ? info : {...info,requiresChoice:false});
    input.sourceLocation=effect.sourceLocation;
    input.mechanism=effect.mechanism;
    context.sourceLocation=input.sourceLocation;
    context.mechanism=input.mechanism;
  }
  const stop=(reason,needsScopeConfirmation=false)=>({ok:false,needsScopeConfirmation,scopeInfo:info,reason,
    previewOnly:needsScopeConfirmation && !!ev?.node?.runtime && !frame.preview});
  if (ev?.scope?.kind==='unbound') return stop(ev.scope.reason);
  if (ev?.scope?.kind==='window' && (input.scope==='global' || effect && effect.mechanism!=='jsKeyframes'))
    return stop('不能把该操作限定在所选时间范围内，请先选择整个实例');
  if (ev && !action.structure && !action.insert && method!=='property.editExpression') {
    if (effect && !info.canLocal && !info.canGlobal) return stop(info.reason);
    if (effect && !effect.editable) return stop('此动画的声明或使用范围无法独立验证');
    if (info.requiresChoice && input.scope!=='global' && input.scope!=='generator') return stop(info.reason,true);
    if (input.scope==='global' && !effect) {
      if (!info.canGlobal) return stop(info.reason??'当前目标没有已验证的共享作用域');
      context.evidence={...ev,binding:ev.definition};
      context.sourceHint=ev.definition;
    }
    if (input.scope==='generator') {
      if (!info.canGenerator) return stop('无法核实生成规则和完整成员');
      const {consumers,binding}=ev.generator;
      info.affectedObjects=info.generatorObjects;
      info.scopeKind='generator';
      info.requiresChoice=true;
      input.consumers=consumers;
      // A rule is one change, not a batch of edits at today's indices.
      // Do not reuse one member's computed style or parent coordinate system.
      for (const member of consumers) {
        if (member.node.svgAttrs?.style || Object.keys(member.node.matchedStyles??{}).length ||
            method==='edit.transform' && JSON.stringify(member.node.svgParentMatrix)!==JSON.stringify(ev.node.svgParentMatrix))
          return stop('成员有独立的样式或坐标系，需分别编辑');
        const local=action.plan({...context,evidence:member},input);
        if (!local.ok) return stop(local.reason);
      }
      context.evidence={...ev,binding};
    }
    if (ev.references?.unknown) return stop(ev.references.reason);
    if (info.affectedObjects.some(id=>frame?.byId.get(id)?.locked)) return stop('共享定义包含锁定的实例');
  }
  const plan=action.plan(context,input);
  return {scopeInfo:info,...plan};
}

// Reuse the same effect resolver against an isolated WebKit observation.
// Never replace the live frame or infer an author's local clock from wall time.
function sampleEffect(context) {
  const {session,time,layerId,trackId,frame,observation,animations,evidence:ev}=context;
  const target=animations.rawTracks.find(t=>t.layerId===layerId && t.id===trackId);
  const node=ev.node;
  if (!node?.runtime || !target || !observation?.bindingOrigin || !Number.isFinite(time) || time<0 ||
      node.tag!==observation.tag || node.domId!==observation.domId ||
      JSON.stringify(canonical(node.origin))!==JSON.stringify(canonical(observation.bindingOrigin)))
    reject('STALE_MAPPING','指定时刻没有相同来源的动画对象');
  session.project.assertCurrent();
  const {computedStyles,runtimeAnimations,runtimeSMIL,svgAttrs,matchedStyles}=observation;
  const byId=new Map(frame.byId);
  byId.set(layerId,{...node,computedStyles,runtimeAnimations,runtimeSMIL,svgAttrs,matchedStyles});
  const evaluated=inspectAnimations({...context,frame:{...frame,byId,time,animations:undefined}});
  const matches=evaluated.rawTracks.filter(t=>t.id===trackId && t.layerId===layerId &&
    t.mechanism===target.mechanism && sameOrigin(t.sourceLocation,target.sourceLocation));
  if (matches.length!==1 || !matches[0].phase) reject('UNBOUND_SCOPE','指定时间内没有可验证的动画局部时钟');
  return {read:toWireTrack(matches[0])};
}

// Publish actual plans for the observed animated properties with their
// tracks. A new selection can use them before a full inspector read completes.
function animationInspection(context) {
  const {animations,frame,session}=context;
  const {tracks,defs,summary}=animations;
  const properties=[];
  const keys=new Map();
  if (frame && !frame.preview) for (const track of tracks) {
    if (!keys.has(track.layerId)) keys.set(track.layerId,new Set());
    keys.get(track.layerId).add(track.propertyKey);
  }
  for (const [layerId,onlyKeys] of keys) {
    const ev=evidence(session,{},layerId);
    if (!ev.node?.runtime) continue;
    ev.driven=animations.drivers.get(layerId);
    const read=inspectLayerProperties({...context,evidence:ev,onlyKeys,layerId,permanentId:ev.node.permanentId,
      svgAttrs:ev.node.svgAttrs,computedStyles:ev.node.computedStyles,mapping:ev.mapping});
    properties.push(...read.properties);
  }
  return {read:{tracks,defs,summary,properties}};
}

function canonical(value) {
  if (Array.isArray(value)) return value.map(canonical);
  if (value && typeof value==='object')
    return Object.fromEntries(Object.keys(value).sort().map(key=>[key,canonical(value[key])]));
  return value;
}

// The digest binds an explicit choice to this exact intent and observation.
// IDs allocated to new keys at translation time are not inputs to the intent.
// The transaction then freezes the actual patch bytes behind a one-use token.
function inspect(session,method,params) {
  if (!isMutation(method)) reject('METHOD_NOT_FOUND','未登记的编辑动作');
  const {planDigest,...intent}=params;
  const input=command(session,method,intent);
  const plan=prepare(session,method,input);
  const targets=new Set();
  const add=id=>{ if (session.frame?.byId.get(id)?.runtime) targets.add(id); };
  add(input.evidence?.node?.id);
  for (const id of plan.runtimeIds??[]) add(id);
  for (const id of input.structureTargets?.keys()??[]) add(id);
  for (const ev of input.consumers??[]) add(ev.node.id);
  if (intent.scope==='global' || intent.scope==='generator' || intent.confirmShared)
    for (const id of plan.scopeInfo?.affectedObjects??[]) add(id);
  const {scopeInfo,reason,needsScopeConfirmation,previewOnly}=plan;
  const properties=changedProperties(method,input).filter(Boolean);
  if (operations.get(method).structure || operations.get(method).insert || method==='asset.configure') properties.push("children");
  const identity=[...targets].map(target=>{
    const node=session.frame.byId.get(target);
    const binding=session.frame.bindings?.get(target);
    const span=loc=>loc && {file:loc.file,start:loc.start,end:loc.end};
    return {target,permanentId:node.identityStability==='structural'?null:node.permanentId,
      identityStability:node.identityStability,tag:node.tag,definition:span(node.hint?.origin),
      three:node.three && [node.three.source,node.three.renderer,node.three.sceneSource,node.three.consumption,node.three.serial,node.three.token],
      call:span(binding),member:binding?.iterationIndex,memberKey:node.svgAttrs?.[node.origin?.keyAttribute]};
  });
  const ranges=plan.edits?.map(({file,start,end})=>({file,start,end}))??[];
  const option={operation:method,ok:!!plan.ok,properties,targets:[...targets],scopeInfo,reason,needsScopeConfirmation,previewOnly:!!previewOnly,
    version:session.transactions.version,observedAt:session.frame?.time,identity,ranges,
    timing:plan.response?.timing};
  const additions=[...plan.assets??[],...Object.entries(plan.sources??{})];
  if (additions.length) option.resources=additions.map(([file,bytes])=>
    ({file,digest:createHash('sha256').update(bytes).digest('hex')}));
  option.digest=createHash('sha256').update(JSON.stringify(canonical([
    session.transactions.version,session.frame?.serial,method,intent,option
  ]))).digest('hex');
  if (planDigest!=null && planDigest!==option.digest) reject('STALE_MAPPING','编辑内容、范围或画面已变化，请重新确认');
  return {input,plan,option};
}

module.exports={appearanceFields,changedProperties,planEditAnimationKeyframe,operations,command,prepare,isMutation,inspect,literalIndex,inspectLayerProperties,scope,attributes,transform,capabilities,appearance,compositing,blendStyles};
