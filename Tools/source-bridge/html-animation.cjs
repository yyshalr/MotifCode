'use strict';

const {createHash}=require('node:crypto');
const {htmlNS,isHTMLImportant,inlineDriverChanged,layoutIssue,setAttribute}=require('./html-ops.cjs');

function htmlTarget(evidence) {
  return !!(evidence?.html || evidence?.binding?.html || evidence?.hint?.origin?.html || evidence?.node?.hint?.origin?.html ||
    evidence?.node?.namespaceURI===htmlNS);
}

// WAAPI dictionaries use JS names. Selectors, CSS, capability keys and
// computed styles use CSS names. Keep custom properties case-sensitive.
const cssKey=key=>key.startsWith('--') ? key : key.replace(/[A-Z]/g,c=>'-'+c.toLowerCase());
const waapiKey=key=>key.startsWith('--') ? key : key.replace(/-([a-z])/g,(_,c)=>c.toUpperCase());
function effectHas(effect,key) {
  return effect.keyframes?.some(k=>Object.keys(k.properties ?? {}).some(name=>
    cssKey(name)===key || (key==='border-radius' && /^border(?:Top|Bottom)(?:Left|Right)Radius$/.test(name))));
}

function htmlAnimationIssue(ev,key) {
  if (isHTMLImportant(ev,key)) return 'CSS !important 会覆盖动画结果';
  return layoutIssue(ev,key);
}

function placement(ev,frame) {
  const {binding:b,files,node}=ev;
  const {element,file}=b;
  const source=files[file];
  let body=element.node.parentNode;
  while (body && body.tagName!=='body') body=body.parentNode;
  if (!body) return {reason:'找不到可插入动画脚本的 HTML 正文'};
  const html=body.parentNode;
  const at=body.sourceCodeLocation?.endTag?.startOffset ?? html.sourceCodeLocation?.endTag?.startOffset ?? source.length;
  const classes=new Map(),ids=new Map();
  let blocked=false;
  function walk(n) {
    if (n.tagName) {
      const attrs=Object.fromEntries(n.attrs.map(a=>[a.name,a.value]));
      if (attrs.id) ids.set(attrs.id,(ids.get(attrs.id)??0)+1);
      for (const name of attrs.class?.split(/\s+/) ?? []) classes.set(name,(classes.get(name)??0)+1);
      if (n.tagName==='meta' && attrs['http-equiv']?.toLowerCase()==='content-security-policy' &&
          /(?:^|;)\s*(?:default-src|script-src(?:-elem)?)\s/i.test(attrs.content)) blocked=true;
    }
    for (const child of n.childNodes ?? []) walk(child);
  }
  walk(html);
  if (blocked || at<b.end) return {reason:'无法确认该文档允许安全插入独立动画脚本'};
  const attrs=element.attrs;
  const simple=name=>/^[a-z_][\w-]*$/i.test(name);
  const peers=[...frame?.byId.values() ?? []].filter(n=>n && n!==node);
  const edits=[];
  let selector;
  if (attrs.id && simple(attrs.id) && ids.get(attrs.id)===1 && (node.domId ?? node.svgAttrs?.id ?? attrs.id)===attrs.id &&
      !peers.some(n=>(n.domId ?? n.svgAttrs?.id)===attrs.id)) {
    selector='#'+attrs.id;
  } else {
    const observed=node.svgAttrs?.class ?? attrs.class ?? '';
    let name=attrs.class?.split(/\s+/).find(c=>simple(c) && classes.get(c)===1 && observed.split(/\s+/).includes(c) &&
      !peers.some(n=>n.svgAttrs?.class?.split(/\s+/).includes(c)));
    if (!name) {
      // No permanent node ID or persistent DOM path is embedded in the work.
      const stem='animation-'+createHash('sha256').update(file+'\n'+source+'\n'+b.start).digest('hex').slice(0,12);
      name=stem;
      for (let i=1;Object.values(files).some(text=>typeof text==='string' && text.includes(name));i++) name=stem+'-'+i;
      const selectorClass=attrs.class ? attrs.class+' '+name : name;
      edits.push({file,selectorClass,...setAttribute(source,element.node,'class',selectorClass)});
    }
    selector='.'+name;
  }
  return {file,selector,at,edits};
}

function planInsertHTML(payload,preview) {
  const {evidence:ev,propertyKey:key,time,value,action='upsert'}=payload;
  if (!ev.binding?.html || !ev.binding.element || !ev.node?.runtime || ev.preview)
    return {ok:false,previewOnly:true,reason:'缺少当前 HTML 实例的独立来源'};
  if (!['upsert','create'].includes(action) || payload.keyframeId || payload.keyframeIds?.length ||
      payload.sourceLocation || payload.keyframeIndex!=null)
    return {ok:false,reason:'未找到要编辑的原生轨道'};
  if (ev.driven?.has(key) || ev.node.runtimeAnimations?.some(effect=>effectHas(effect,key)) || inlineDriverChanged(ev,key))
    return {ok:false,reason:'已有动画控制该属性，需要先确认现有轨道的写入范围'};
  const site=preview ? preview.htmlPlacement ??= placement(ev,payload.frame) : placement(ev,payload.frame);
  if (site.reason) return {ok:false,reason:site.reason};
  const {file,selector,at,edits}=site;
  const literal=JSON.stringify(value).replaceAll('<','\\u003c');
  // A zero-duration effect with forwards fill starts exactly at the sole
  // authored stop. The underlying style remains in force before its delay.
  const after='\n<script>document.querySelector("'+selector+'")?.animate([{offset:1, '+waapiKey(key)+': '+literal+
    '}], {duration:0, delay:'+milliseconds(time)+', fill:"forwards"});</script>\n';
  return {ok:true,edits:[...edits,{file,start:at,end:at,before:'',after}]};
}

const milliseconds=t=>Number((1000*t).toFixed(3));

// Only a standalone expression with a complete single-property interval can
// safely move both endpoints. Never retime a user's shared or repeated effect.
function standaloneInterval(ast,node,options,frames,properties,duration,delay) {
  if (properties.length!==1 || !frames.length || !(duration>=0) || !(delay>=0) ||
      options?.size!==3 || options.get('fill')?.value?.value!=='forwards' ||
      !ast.body.some(s=>s.type==='ExpressionStatement' && (s.expression===node ||
        s.expression.type==='ChainExpression' && s.expression.expression===node)) ||
      !frames.every(f=>f.editable && f.fields.has(properties[0]) && f.fields.has('offset') &&
        !f.fields.has('composite') && typeof f.fields.get('offset').value.value==='number')) return;
  const length=options.get('duration')?.value, begin=options.get('delay')?.value;
  if (typeof length?.value!=='number' || typeof begin?.value!=='number' ||
      frames.at(-1).offset!==1 || (duration===0 ? frames.length!==1 : frames[0].offset!==0)) return;
  return {length,begin};
}

function intervalEdits(anim,items,src) {
  const begin=items[0].t, length=items.at(-1).t-begin;
  const edits=[];
  for (const [key,value] of Object.entries({begin,length})) {
    const span=anim.interval[key];
    if (milliseconds(value)===span.value) continue;
    const start=anim.baseOffset+span.start,end=anim.baseOffset+span.end;
    edits.push({file:anim.sourceLocation.file,start,end,before:src.slice(start,end),after:String(milliseconds(value))});
  }
  return {begin,length,edits};
}

module.exports={htmlTarget,cssKey,waapiKey,effectHas,htmlAnimationIssue,planInsertHTML,standaloneInterval,intervalEdits};
