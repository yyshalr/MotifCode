'use strict';

const {compositeBinding,privateConsumer,consumptionProven,validTemplate,geometryEvidence,geometryNames:geometry}=require('./source-proof.cjs');

function returnedMember(origin,calls,name,attrs) {
  if (!name || !/^(id|data-[\w:.-]+)$/.test(name) || name==='data-label' || origin.inLoop || origin.selector===null) return;
  const value=attrs?.[name];
  const loops=calls.filter(c=>c.inLoop);
  const site=loops[0];
  if (loops.length!==1 || site.kind!=='call' || !site.direct || !site.memberProof ||
      typeof value!=='string' || !value) return;
  const {values,prefix,suffix,count}=site.memberProof;
  if (values) {
    if (!values.includes(value)) return;
  } else {
    const number=Number(value.slice(prefix.length,value.length-suffix.length));
    if (!Number.isSafeInteger(number) || number<0 || number>=count || prefix+number+suffix!==value) return;
  }
  const tag=origin.convertedFrom??origin.tag;
  const selector=JSON.stringify([tag,name,value,origin.selector?JSON.parse(origin.selector):null]);
  return {site,selector};
}

function workspaceRevision(session) {
  return session.transactions?.revision ?? session.project.workspace.revision;
}

function sourceHint(session, params, mapping) {
  if (params.sourceOrigin) {
    const { index, revision }=params.sourceOrigin;
    if (workspaceRevision(session)!==revision)
      throw Object.assign(Error('Source changed after the runtime mapping was observed'),{code:'STALE_MAPPING'});
    const origin=session.originTable[index];
    if (!Number.isInteger(index) || !origin || origin.index!==index)
      throw Object.assign(Error('The selected runtime element has no verified source location'),{code:'STALE_MAPPING'});
    const {callsiteIndices=[],memberIndex,memberCount,iterationIndex}=params.sourceOrigin;
    if (!Array.isArray(callsiteIndices) || callsiteIndices.some(i=>!Number.isInteger(i) ||
        !['call','container'].includes(session.originTable[i]?.kind)) || origin.kind)
      throw Object.assign(Error('Invalid runtime call evidence'),{code:'STALE_MAPPING'});
    const calls=callsiteIndices.map(i=>session.originTable[i]);
    // A branch can select two calls rather than two literals. Its discriminator
    // belongs to this return path only, never to the shared producer globally.
    const branch=calls.find(c=>c.branchResult);
    const selector=origin.selector===undefined && branch?.branchShape && branch.branchShape.file===origin.file &&
      branch.branchShape.literal===origin.literalStart && branch.branchSelectors?.[origin.convertedFrom??origin.tag];
    const resolved=selector?{...origin,selector}:origin;
    const member=returnedMember(resolved,calls,params.sourceOrigin.keyAttribute,params.svgAttrs);
    return {file:origin.file,start:origin.start,end:origin.end,origin:resolved,member,
      calls,memberIndex,memberCount,iterationIndex};
  }
  const hint=params.sourceHint || mapping?.callsite || params.mapping?.callsite;
  if (!hint) return undefined;
  const contents=session.project.workspace.files[hint.file];
  if (typeof contents!=='string' || !Number.isInteger(hint.start) || !Number.isInteger(hint.end) ||
      hint.start<0 || hint.end<=hint.start || hint.end>contents.length) return undefined;
  // Call expressions locate an instance. Only an actual SVG tag can be the target of a tag patch.
  if (!/^\s*<[A-Za-z]/.test(contents.slice(hint.start,hint.end))) return undefined;
  return {file:hint.file,start:hint.start,end:hint.end};
}

function applyRanges(source, ranges, file) {
  let end=source.length;
  let text=source;
  for (const edit of [...ranges].sort((a,b)=>b.start-a.start || b.end-a.end)) {
    if (!Number.isInteger(edit.start) || !Number.isInteger(edit.end) ||
        edit.start<0 || edit.end<edit.start || edit.end>end ||
        (edit.before!=null && edit.before!==source.slice(edit.start,edit.end))) {
      throw Object.assign(Error(`Overlapping or stale source edit: ${file}`),{code:'STALE_MAPPING'});
    }
    const replacement=edit.after ?? edit.replacement ?? edit.text ?? '';
    text=text.slice(0,edit.start)+replacement+text.slice(edit.end);
    end=edit.start;
  }
  return text;
}


const {validateReplacement}=require('./runtime/engine/model.cjs');
const acorn = require('./runtime/node_modules/acorn');
const postcss = require('./runtime/node_modules/postcss');
const {planDOMAttributes} = require('./runtime/engine/dom-bindings.cjs');
const {walkScript} = require('./runtime/engine/source-graph.cjs');
const {posix:path} = require('node:path');
const {syntaxAt, inRenderExpression, findOpeningTagEnd, upsertAttributeInOpeningTag, readAttrRawValue,
  readOpeningTagAttributes, encodeMarkup} = require('./layer-ops.cjs');

// All properties inspected on a frame share the same immutable module AST.
const modules=new Map();
function parse(text) {
  if (modules.has(text)) return modules.get(text);
  try {
    const ast=acorn.parse(text, {ecmaVersion:'latest',sourceType:'module'});
    if (modules.size>=16) modules.delete(modules.keys().next().value);
    modules.set(text,ast);
    return ast;
  } catch { return null; }
}

function renderFunction(ast) {
  if (!ast) return null;
  const declarations=ast.body.filter(n=>n.type==='ExportNamedDeclaration');
  const alias=declarations.flatMap(n=>n.specifiers).find(n=>n.exported.name==='frameSVG')?.local.name;
  for (const item of alias?ast.body:declarations) {
    const node=item.declaration ?? item;
    const name=alias ?? 'frameSVG';
    const fn=node.type==='FunctionDeclaration' && node.id.name===name ? node :
      node.kind==='const' && node.declarations.find(d=>d.id.name===name)?.init;
    if (fn && !fn.async && !fn.generator && (fn.params?.length===0 || fn.params?.[0]?.type==='Identifier')) return fn;
  }
  return null;
}

function validSpan(src, loc) {
  return typeof src==='string' && Number.isSafeInteger(loc.start) && Number.isSafeInteger(loc.end) &&
    loc.start>=0 && loc.start<loc.end && loc.end<=src.length;
}

function cachedUse(calls,producer) {
  return producer && calls.find(c=>c.cached && c.file===producer.file &&
    c.cached.start===(producer.literalStart ?? producer.start) && c.cached.end===(producer.literalEnd ?? producer.end));
}

// A positional index is a legitimate member key only for a proven integer range
// with one result per iteration. Never index into a filtered or sorted scene.
function iterationBinding(files, hint, tag) {
  const {origin,calls,iterationIndex}=hint;
  if (!Number.isSafeInteger(iterationIndex) || iterationIndex<0) return null;
  const iterator=[origin,...calls].find(item=>item?.iterationName);
  if (!iterator?.iterationShapes?.some(s=>s.tag===tag && s.file===origin.file && s.literal===origin.literalStart)) return null;
  const ast=parse(files[iterator.file]);
  const path=syntaxAt(ast,iterator.start);
  const callback=path.findLast(n=>n.start===iterator.fnStart);
  const producer=path[path.indexOf(callback)-1];
  if (producer?.type!=='CallExpression') return null;
  const direct=producer.callee.property?.name==='from';
  const count=direct?producer.arguments[0].properties.find(p=>p.key?.name==='length')?.value:producer.arguments[0];
  const join=path[path.indexOf(producer)-2];
  const invocation=direct && join?.callee?.property?.name==='join' && !join.callee.computed &&
    join.arguments[0]?.value==='' ? join:producer;
  if (direct && invocation===producer) return null;
  let owner=path.slice(0,path.indexOf(invocation)).findLast(n=>/Function(?:Declaration|Expression)$/.test(n.type));
  let site={file:iterator.file,start:invocation.start,end:invocation.end};
  let size=count?.value;
  let expression=invocation, parameter=count?.name;
  // A helper forwarding the unchanged result is not the instance boundary.
  // Keep walking through exact return edges to select row() rather than a
  // shared marks(n) inside row(). Never step over another loop or aggregate.
  const start=direct ? calls.indexOf(iterator) : calls.findIndex(c=>c.file===site.file && c.start===site.start && c.end===site.end);
  if (!direct && start<0) return null;
  for (let i=start+1; owner && owner!==renderFunction(parse(files[site.file])); i++) {
    const returned=owner.body.type==='BlockStatement'?owner.body.body.at(-1)?.argument:owner.body;
    const conditional=owner.body.type==='BlockStatement' &&
      owner.body.body.slice(0,-1).some(n=>n.type!=='VariableDeclaration');
    if (returned!==expression || conditional) {
      if (expression===invocation || calls[i]?.direct && calls[i].repeated) return null;
      break;
    }
    const outer=calls[i];
    if (!outer?.direct || outer.inLoop || !validSpan(files[outer.file],outer)) return null;
    const route=syntaxAt(parse(files[outer.file]),outer.start);
    const callee=route.find(n=>n.start===outer.start && n.end===outer.end);
    if (callee?.type!=='CallExpression') return null;
    if (parameter) {
      const param=owner.params.findIndex(p=>(p.left??p).name===parameter);
      if (param<0) return null;
      const arg=callee.arguments[param] ?? owner.params[param]?.right;
      size=arg?.value;
      parameter=arg?.name;
    }
    site=outer;
    expression=callee;
    owner=route.findLast(n=>/Function(?:Declaration|Expression)$/.test(n.type));
  }
  if (!Number.isSafeInteger(size) || size<=iterationIndex) return null;
  if (!owner) site=cachedUse(calls,site) ?? site;
  // The proven branches have distinct input tags. A later conversion can
  // collapse those tags, so keep testing the branch's original input tag.
  const selector=iterator.iterationShapes.length>1 ? JSON.stringify([tag]) : undefined;
  return {file:site.file,start:site.start,end:site.end,kind:'instance',tag,iterationIndex,size,selector};
}

// A single caller in a forwarding function does not prove a private path.
// Match every observed function span back to the renderer. Imported aliases
// are valid only when the source graph proves a single use across modules.
function privatePath(entry,renderer,owner,calls) {
  const matches=fn=>fn && owner?.file===fn.file && owner.fnStart===fn.start && owner.fnEnd===fn.end;
  const root=renderer && {file:entry,start:renderer.start,end:renderer.end};
  for (const call of calls) {
    if (matches(root)) return true;
    if (!call.direct || call.inLoop || !matches(call.soleTarget)) return false;
    owner=call;
  }
  return !!matches(root);
}

function resolveBinding(args) {
  const original = args.sourceHint?.origin?.convertedFrom;
  const binding=resolveSource(original?{...args,tag:original}:args);
  if (!consumptionProven(args.files,binding,args.sourceHint)) return null;
  if (!original) return binding;
  if (!binding || args.tag!=='path') return null;
  const call=wrappers(args.files[binding.file],binding.start).find(w=>w.arguments[4]?.value===true &&
    w.arguments[8]?.value===binding.selector &&
    w.arguments[1]?.value===original && (w.arguments[5]?.value??undefined)===binding.iterationIndex);
  return call ? {...binding,tag:'path',baseTag:original} : null;
}

function resolveSource({files,entry,sourceHint:hint,tag}) {
  if (!hint || !validSpan(files[hint.file],hint)) return null;
  const source=files[hint.file];
  const name=source.slice(hint.start,hint.end).match(/^<([\w:-]+)/)?.[1];
  if (!name || tag && tag.toLowerCase()!==name.toLowerCase()) return null;
  tag=name;
  const direct={file:hint.file,start:hint.start,end:hint.end,tag,kind:'tag'};
  if (/\.(?:svg|html?)$/i.test(hint.file)) return {...direct,canAnimate:true};
  if (!/\.m?js$/i.test(entry)) return null;
  const renderer=renderFunction(parse(files[entry]));
  const {origin,calls=[]}=hint;
  // The entry clock exists only during a render. A call in a module
  // initializer is not animated merely because a renderer uses its output.
  const atRender=site=>renderer && site.file===entry &&
    renderer.body.start<=site.start && site.end<=renderer.body.end;
  const initializer=calls.findLast(c=>c.fnStart===null);
  const clocked=site=>!!renderer?.params?.length && (atRender(site) || calls.indexOf(site)>calls.indexOf(initializer) && calls.some(atRender));
  const composite=compositeBinding(files,entry,renderer,hint,tag);
  if (composite) return composite;
  if (calls.some(c=>c.cached?.local || c.cached && c.indirect) && !origin?.inLoop && !calls.some(c=>c.inLoop))
    return null;
  if (hint.member) {
    const {site,selector}=hint.member;
    const position=calls.indexOf(site);
    if (!validSpan(files[site.file],site) || !clocked(site) ||
        calls.slice(0,position).some(c=>c.branchResult && !origin.selector)) return null;
    // Follow direct forwarders to the enclosing renderer or dispatcher. A
    // single hit today cannot disambiguate another caller on a later frame.
    for (const call of calls.slice(position+1)) {
      if (call.repeated) return null;
      if (!call.direct) break;
      if (!call.soleTarget) return null;
    }
    return {file:site.file,start:site.start,end:site.end,kind:'instance',tag,selector,byKey:site.memberProof.read,canAnimate:true};
  }
  if (hint.memberCount>1 || origin?.inLoop || calls.some(c=>c.inLoop)) {
    const member=iterationBinding(files,hint,tag);
    const site=member && calls.find(c=>c.file===member.file && c.start===member.start && c.end===member.end);
    const proof=site ? privateConsumer(files,entry,renderer,site,calls.slice(calls.indexOf(site)+1)) : {};
    return proof && member ? {...member,...proof,canAnimate:clocked(site ?? member)} : null;
  }
  const ast=parse(source);
  const route=syntaxAt(ast,hint.start);
  const literal=route.findLast(n=>n.type==='TemplateLiteral'||n.type==='Literal');
  if (!literal || route.some(n=>n.type==='TaggedTemplateExpression')) return null;
  const quote=source[literal.start];
  if (renderer && hint.file===entry && inRenderExpression(route,renderer)) {
    if (origin?.parts && origin.literalStart===literal.start) {
      const endQuote=source[origin.literalEnd-1];
      if (!['"',"'"].includes(endQuote) || source[hint.end-1]!=='>') return null;
      return {...direct,kind:'instance',localTag:true,quote,endQuote,parts:origin.parts,canAnimate:clocked(direct)};
    }
    const opening=findOpeningTagEnd(source,hint.start);
    return {...direct,quote,end:opening?.openEnd??hint.end,canAnimate:!!opening && opening.openEnd<=literal.end && clocked(direct)};
  }
  if (origin?.selector===null || source.includes('__svgEdit(') &&
      wrappers(source,hint.start).some(node=>node.arguments[0]===literal)) {
    if (!privatePath(entry,renderer,origin,calls)) return null;
    return {...direct,kind:'instance',localTag:true,quote,canAnimate:clocked(calls[0])};
  }
  // Cross-module call edges are gathered while evaluating this frame. Stop at
  // the first dispatcher or aggregate that cannot isolate the target's tag.
  const use=cachedUse(calls,initializer ?? origin);
  let site;
  for (let i=use?calls.indexOf(use):0;i<calls.length;i++) {
    const call=calls[i];
    if (call.cached && call!==use) break;
    if (call.kind!=='call' || !call.direct) break;
    site=call;
    if (call.branchResult) {
      const next=calls[i+1];
      if (origin?.selector && call.branchSelectors?.[tag]===origin.selector && next?.kind==='call' && next.direct)
        continue;
      // A reassigned value or unresolved leaf alternative must stay on a
      // private path. Calls nested in a composite expression stay at their own
      // lexical site and cannot inherit the enclosing fragment's selector.
      if (next?.repeated || (call.changesProducer || call.branchShape) && next &&
          !privatePath(entry,renderer,call,calls.slice(i+1))) return null;
      break;
    }
    if (call.repeated) break;
  }
  if (!site || !validSpan(files[site.file],site)) return null;
  const remaining=calls.slice(calls.indexOf(site)+1);
  const proof=privateConsumer(files,entry,renderer,site,remaining);
  if (!proof) return null;
  const target=syntaxAt(parse(files[site.file]),site.start).find(n=>n.start===site.start && n.end===site.end);
  if (site.cached || site.reference ? target?.type!=='Identifier' || target.name!==site.callee :
      target?.type!=='CallExpression' || target.callee.name!==site.callee) return null;
  return {file:site.file,start:site.start,end:site.end,kind:'instance',tag,...proof,selector:origin?.selector,canAnimate:clocked(site)};
}

const deny=reason=>({ok:false,previewOnly:true,reason});
const range=(files,file,start,end,after)=>({file,start,end,before:files[file].slice(start,end),after});
// This function is emitted with a path edit. It consumes the evaluated
// opening tag, so the renderer, its parameters and side effects run once.
// Unsupported shapes keep their original markup for that render.
function __svgEditGeometry(open,plan) {
  const attr=Object.fromEntries([...open.matchAll(/\s+([\w:.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/g)]
    .map(([,key,a,b])=>[key,a??b]));
  const number=/[-+]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?/gi;
  const {tag,path,base,shape,commands}=plan;
  const geometry=tag==='rect' ? [+ (attr.x??0),+ (attr.y??0),+attr.width,+attr.height] :
    tag==='path' ? [] : [+ (attr.cx??0),+ (attr.cy??0),+(attr.r??attr.rx),+(attr.r??attr.ry)];
  if (tag==='path') {
    const text=attr.d??'';
    if (text.replace(number,'#').replace(/[\s,]/g,'')!==commands) return;
    geometry.push(...(text.match(number)??[]).map(Number));
  } else if (!(geometry[2]>0 && geometry[3]>0) || tag==='rect' && (+attr.rx || +attr.ry)) return;
  if (!geometry.every(Number.isFinite)) return;
  let i=0;
  const d=path.replace(number,value=>{
    const k=i++, axis=k%2;
    const delta=tag==='path' ? geometry[k]-base[k] :
      geometry[axis]-shape[axis] + (base[k]-shape[axis])*(geometry[axis+2]/shape[axis+2]-1);
    return String(+value+delta);
  });
  if (i===base.length && !/NaN|Infinity/.test(d)) return {d};
}

function pathProgram(ev,path,pathBasis) {
  const {tag,svgAttrs:attrs}=ev.node??{};
  if (!attrs || !['path','rect','circle','ellipse'].includes(tag) || typeof pathBasis!=='string' || typeof path!=='string') return;
  // VectorPathEngine emits explicit absolute coordinate pairs. No scale or
  // translation is applied to a relative segment, a flag or an arc radius.
  const number=/[-+]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?/gi;
  const commands=text=>text.replace(number,'#').replace(/[\s,]/g,'');
  const values=text=>(text.match(number)??[]).map(Number);
  const syntax=commands(pathBasis);
  if (!/^M##(?:[ML]##|C######|Z)*$/.test(syntax) || syntax!==commands(path)) return;
  const base=values(pathBasis);
  const shape=tag==='rect' ? [+(attrs.x??0),+(attrs.y??0),+attrs.width,+attrs.height] :
    tag==='path' ? [] : [+(attrs.cx??0),+(attrs.cy??0),+(attrs.r??attrs.rx),+(attrs.r??attrs.ry)];
  if (![...base,...shape,...values(path)].every(Number.isFinite)) return;
  if (tag==='path') {
    if (!attrs.d || commands(attrs.d)!==syntax || !values(attrs.d).every((v,i)=>Math.abs(v-base[i])<=0.00501)) return;
    // Use the unrounded source as the reference for future frames.
    return {tag,path,base:values(attrs.d),commands:syntax};
  }
  if (!(shape[2]>0 && shape[3]>0)) return;
  if (tag==='rect' && (Number(attrs.rx??0)!==0 || Number(attrs.ry??0)!==0)) return;
  const [x,y,w,h]=shape;
  const corners=tag==='rect' ? [x,y,x+w,y,x+w,y+h,x,y+h] : [x+w,y,x,y+h,x-w,y,x,y-h,x+w,y];
  const points=tag==='rect' ? base : [base[0],base[1],...base.filter((_,i)=>i>=2 && (i-2)%6>=4)];
  if (corners.length!==points.length || corners.some((v,i)=>Math.abs(points[i]-v)>0.00501)) return;
  return {tag,path,base,shape};
}

function planGeometry(ev,change) {
  const {attributes,convertToPath,pathBasis}=change;
  const facts=geometryEvidence(ev,convertToPath);
  if (facts.reason) return deny(facts.reason);
  const pathChange=facts.dynamic && pathProgram(ev,attributes.d,pathBasis);
  if (facts.dynamic && !pathChange) return deny('原几何位置或轮廓含动态表达式，静态化会丢失运动。请保留原图元或只移动兼容的锚点');
  return planAttributes({...change,files:ev.files,entry:ev.entry,binding:ev.binding,pathChange});
}



// Emitted into the target module. It receives the already evaluated SVG fragment,
// not a saved copy of the scene. Values never become executable template code.
function __svgEdit(fragment, tag, attrs, prefix, convert, member, count, active=true, selector, input, argument) {
  if (!active || typeof fragment!=='string') return fragment;
  const openings=svg=>[...svg.matchAll(/<!--[\s\S]*?-->|<([A-Za-z][\w:-]*)(?:[^<>"']|"[^"]*"|'[^']*')*>/g)];
  const tags=openings(fragment);
  if (member==='all') {
    if (tags.length!==count || tags.some(m=>m[1]!==tag || !m[0].endsWith('/>'))) return fragment;
    let end=0, result='';
    for (const m of tags) {
      result+=fragment.slice(end,m.index)+__svgEdit(m[0],tag,attrs,prefix,convert);
      end=m.index+m[0].length;
    }
    return result+fragment.slice(end);
  }
  let slot=member;
  if (selector) {
    const [base,name,value,branch]=JSON.parse(selector);
    const before=openings(input);
    const contains=(open,name,value)=>!name || [...open.matchAll(/\s+([\w:.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/g)]
      .some(([,key,a,b])=>key===name && (value===null || (a??b)===value));
    if (branch!==undefined) {
      // Resolve the argument again inside this invocation on every render.
      // Other roots (e.g. a shadow) can precede an instance with the same tag.
      if (argument!==value) return fragment;
      const hits=before.filter(m=>m[1]===base && contains(m[0],name,value));
      if (hits.length!==1 || before.length!==tags.length ||
          branch && (base!==branch[0] || !contains(hits[0][0],branch[1],branch[2]))) return fragment;
      slot=before.indexOf(hits[0]);
    } else if (member!=null) {
      if (before[member]?.[1]!==base) return fragment;
    } else {
      const open=before.find(m=>m[1]===base)?.[0];
      if (!open || !contains(open,name,value)) return fragment;
    }
  }
  let match;
  if (slot!=null) {
    if (member!=null && (tags.length!==count || tags.some(m=>!m[0].endsWith('/>')))) return fragment;
    match=tags[slot];
  } else {
    const same=tags.filter(m=>m[1]===tag);
    if (same.length!==1 && !(tag==='g' && same[0] && !fragment.slice(0,same[0].index).trim())) return fragment;
    match=same[0];
  }
  if (!match || match[1]!==tag) return fragment;
  const original=match[0];
  if (typeof attrs==='function' && !(attrs=attrs(original))) return fragment;
  let open=original;
  if (convert && !open.endsWith('/>')) return fragment;
  const escape=value=>String(value).replace(/&/g,'&amp;').replace(/"/g,'&quot;').replace(/</g,'&lt;');
  const changes=new Map(Object.entries(attrs).filter(([,v])=>v!==undefined));
  if (prefix) changes.set('transform',prefix);
  open=open.replace(/\s+([\w:.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/g,(raw,name,a,b)=>{
    if (convert && /^(cx|cy|r|x|y|width|height|rx|ry|x1|x2|y1|y2|points)$/.test(name)) return '';
    if (!changes.has(name)) return raw;
    const value=changes.get(name);
    changes.delete(name);
    if (prefix && name==='transform') return ' transform="'+escape(prefix)+' '+(a??b).replace(/"/g,'&quot;')+'"';
    return value==null?'':' '+name+'="'+escape(value)+'"';
  });
  if (convert) open=open.replace(/^<[\w:-]+/,'<path');
  let extra='';
  for (const [name,value] of changes) if (value!=null) extra+=' '+name+'="'+escape(value)+'"';
  open=open.replace(/\/?>$/,end=>extra+end);
  return fragment.slice(0,match.index)+open+fragment.slice(match.index+original.length);
}

const editHelper=__svgEdit.toString();
// A pre-existing, byte-verified helper can still handle non-parametric edits.
const scalarHelper=editHelper.slice(0,editHelper.indexOf("  if (member==='all')"))+editHelper.slice(editHelper.indexOf('  let slot=member;'));
const originalHelper=scalarHelper.replace(/^  if \(typeof attrs==='function'.*\n/m,'');
function existingHelper(text) {
  if (text.includes(editHelper)) return editHelper;
  if (text.includes(scalarHelper)) return scalarHelper;
  if (text.includes(originalHelper)) return originalHelper;
}

function __svgEditIn(key, evaluate) {
  if (!evaluate) return __svgEditContext===key;
  const previous=__svgEditContext;
  __svgEditContext=key;
  try { return evaluate(); } finally { __svgEditContext=previous; }
}

function isolateCall(files,target,site,edits) {
  const {file,start,end,key}=site;
  const src=files[file];
  const helper='let __svgEditContext;\nexport '+__svgEditIn.toString()+'\n';
  const pos=text=>text.startsWith('#!')?text.indexOf('\n')+1:0;
  if (!src.includes(helper)) {
    if (/\b__svgEdit(?:In|Context)\b/.test(src)) return false;
    edits.push(range(files,file,pos(src),pos(src),helper));
  }
  const route=syntaxAt(parse(src),start);
  const wrapped=route.find(n=>n.callee?.name==='__svgEditIn' && n.arguments[1]?.body?.start===start &&
    n.arguments[1].body.end===end);
  if (wrapped && wrapped.arguments[0]?.value!==key) return false;
  if (!wrapped) {
    const at=route.find(n=>n.start===start && n.end===end && n.type==='CallExpression');
    if (!at) return false;
    let valid=true;
    walkScript(at,n=>{
      if (n.type==='AwaitExpression' || n.type==='YieldExpression' || n.callee?.name==='eval') valid=false;
    });
    if (!valid) return false;
    edits.push(range(files,file,start,end,'__svgEditIn('+JSON.stringify(key)+', () => '+src.slice(start,end)+')'));
  }
  if (target!==file) {
    let ref=path.relative(path.dirname(target),file).split('/').map(encodeURIComponent).join('/');
    if (!ref.startsWith('.')) ref='./'+ref;
    const link='import { __svgEditIn } from '+JSON.stringify(ref)+';\n';
    if (!files[target].includes(link)) {
      if (/\b__svgEditIn\b/.test(files[target])) return false;
      const start=pos(files[target]);
      edits.push(range(files,target,start,start,link));
    }
  }
  return true;
}

function editCall(files,binding,attrs,prefix,convert,edits,pathChange) {
  const {file,tag,iterationIndex,size}=binding;
  let {start,end}=binding;
  const src=files[file];
  const helper=existingHelper(src);
  if (binding.generator && helper && helper!==editHelper) return false;
  if (pathChange) {
    if (helper===originalHelper) return false;
    const geometrySource=__svgEditGeometry.toString();
    if (!src.includes(geometrySource)) {
      if (/\b__svgEditGeometry\b/.test(src)) return false;
      const at=src.startsWith('#!')?src.indexOf('\n')+1:0;
      edits.push(range(files,file,at,at,geometrySource+'\n'));
    }
    attrs='open => __svgEditGeometry(open, '+JSON.stringify(pathChange)+')';
  }
  if (!helper) {
    if (/\b__svgEdit\b/.test(src)) return false;
    const initial=src.startsWith('#!')?src.indexOf('\n')+1:0;
    edits.push(range(files,file,initial,initial,editHelper+'\n'));
  }
  const args=[JSON.stringify(tag),attrs,prefix,String(convert)];
  if (iterationIndex!=null) args.push(binding.generator ? '"all"' : iterationIndex,size);
  if (binding.window || binding.selector || binding.invocation) {
    if (iterationIndex==null) args.push('null','null');
    let gate=binding.window?'__svgEditSample(null,'+binding.window.start+','+binding.window.end+')':'true';
    if (binding.invocation) {
      if (!isolateCall(files,file,binding.invocation,edits)) return false;
      gate='__svgEditIn('+JSON.stringify(binding.invocation.key)+') && '+gate;
    }
    args.push(gate);
    if (binding.selector) args.push(JSON.stringify(binding.selector),'__svgEditInput');
    if (binding.byKey) args.push('__svgEditArgument');
  }
  // All members of this expression share a single evaluation of the raw input.
  const scope=binding.selector && syntaxAt(parse(src),start)
    .findLast(n=>branchInput(n)?.start===start && branchInput(n).end===end);
  const outer=scope?.callee.body ?? wrappers(src,start).find(w=>(w.arguments[1].value===tag ||
    (binding.baseTag===w.arguments[1].value && w.arguments[4]?.value===true)) &&
    (w.arguments[5]?.value??undefined)===(binding.generator?'all':iterationIndex));
  if (outer) {start=outer.start;end=outer.end;}
  const original=src.slice(start,end);
  let after;
  if ((binding.kind==='tag' || binding.localTag) && !outer) {
    const q=binding.quote;
    if (!q || !original.endsWith('>')) return false;
    const endQuote=binding.endQuote??q;
    const expr='__svgEdit('+q+original+endQuote+', '+args.join(', ')+')';
    after=q==='`'?'${'+expr+'}':q+' + '+expr+' + '+endQuote;
  } else if (binding.selector && !outer) {
    // Keep the original input in lexical scope. A geometry edit may replace
    // the very attribute that identifies a branch. Never sample the call twice.
    // Capture the proven primitive before the renderer can mutate a row.
    const params=binding.byKey?'(__svgEditArgument, __svgEditInput)':'__svgEditInput';
    const input=binding.byKey?binding.byKey+', '+original:original;
    after='('+params+' => __svgEdit(__svgEditInput, '+args.join(', ')+'))('+input+')';
  } else {
    after='__svgEdit('+original+', '+args.join(', ')+')';
  }
  edits.push(range(files,file,start,end,after));
  return true;
}

function planAttributes({files,entry,binding,attributes={},styles={},prependTransform='',convertToPath=false,pathChange}) {
  if (!binding || !validSpan(files[binding.file],binding)) return deny('无法验证目标属性的实例来源');
  if (binding.html) return deny('HTML 节点需要使用 CSS 属性规划器');
  if (Object.keys(attributes).some(key=>!/^[-a-zA-Z_][\w:.-]*$/.test(key) || /^on/i.test(key)))
    return deny('无效的 SVG 属性名称');
  const edits=[];
  const {file,start,end,tag,quote}=binding;
  const source=files[file];
  const keys=Object.keys(attributes);
  const openTag=binding.kind==='tag' ? source.slice(start,end) : '';
  const style=readAttrRawValue(openTag,'style') ?? binding.attributes?.style;
  if (style || Object.keys(styles).length) {
    const changes={...styles};
    for (const key of keys) {
      if (style && new RegExp('(?:^|;)\\s*'+key+'\\s*:','i').test(style)) changes[key]=attributes[key];
    }
    if (Object.keys(changes).length) {
      if (style?.includes('$'+'{') || (binding.kind==='instance' && style))
        return deny('无法隔离实例的动态内联样式');
      let declarations;
      try { declarations=postcss.parse(style??''); }
      catch { return deny('内联样式无法解析'); }
      attributes={...attributes};
      for (const [name,value] of Object.entries(changes)) {
        const declarationsForKey=declarations.nodes.filter(n=>n.type==='decl' && n.prop.toLowerCase()===name);
        if (declarationsForKey.length>1 || /\bvar\s*\(/i.test(declarationsForKey[0]?.value))
          return deny('需要保留共享 CSS 变量或层叠声明');
        const existing=declarationsForKey[0];
        if (value==null || value==='') existing?.remove();
        else {
          const important=/\s*!important\s*$/i;
          const text=String(value);
          const plain=text.replace(important,'');
          if (existing) {
            existing.value=plain;
            if (text!==plain) existing.important=true;
          } else declarations.append({prop:name,value:plain,important:text!==plain});
        }
        delete attributes[name];
      }
      attributes.style=declarations.toString() || null;
    }
  }
  if (binding.kind==='dom') return planDOMAttributes(source,binding,attributes,prependTransform,convertToPath,geometry);
  const wrapped=source.includes('__svgEdit(')?wrappers(source,start):[];
  if (wrapped.some(call=>activeInWindow(call,binding) && call.arguments[8]?.value===binding.selector &&
      call.arguments[1]?.value===tag && (call.arguments[5]?.value??undefined)===binding.iterationIndex &&
      call.arguments[2]?.properties?.some(p=>keys.includes(p.key?.value) && p.value?.type==='CallExpression')))
    return deny('该属性已有动画，请编辑相应的轨道');
  const dynamic=quote && keys.some(key=>readAttrRawValue(source.slice(start,end),key)?.includes('${'));
  if (binding.window && (!binding.canAnimate || !clockEdits(files,entry,file,edits))) return deny('无法确认所选时间范围的入口时钟');
  if (binding.kind==='instance' || dynamic || pathChange || wrapped.length || binding.window) {
    if (!editCall(files,binding,JSON.stringify(attributes),JSON.stringify(prependTransform),convertToPath,edits,pathChange))
      return deny('无法隔离当前调用实例');
  } else if (binding.kind==='tag') {
    let open=files[file].slice(start,end);
    if (!open.endsWith('>') || !open.startsWith('<'+tag)) return deny('无法验证完整的 SVG 开标签');
    if (convertToPath) {
      if (!open.endsWith('/>')) return deny('转换需要独立图元');
      for (const key of geometry) open=upsertAttributeInOpeningTag(open,key,null);
      open=open.replace(/^<[\w:-]+/,'<path');
    }
    for (const [key,value] of Object.entries(attributes)) {
      if (value===undefined) continue;
      open=upsertAttributeInOpeningTag(open,key,value,{quote});
    }
    if (prependTransform) {
      const attr=readOpeningTagAttributes(open).find(a=>a.name==='transform');
      if (attr && attr.valueStart!=null) {
        const before=encodeMarkup(prependTransform.replace(/&/g,'&amp;').replace(/"/g,'&quot;').replace(/'/g,'&apos;'),quote);
        open=open.slice(0,attr.valueStart)+before+' '+open.slice(attr.valueStart);
      } else open=upsertAttributeInOpeningTag(open,'transform',prependTransform,{quote});
    }
    if (files[file].slice(start,end)!==open) edits.push(range(files,file,start,end,open));
  } else return deny('没有可持久化的实例绑定');
  return {ok:true,edits};
}


// The entry clock is dynamically scoped to a synchronous renderer call. Helpers
// may receive arbitrary local times; a composition samples the user's song time.
function clockEdits(files,entry,file,edits) {
  const src=files[entry];
  const fn=renderFunction(parse(src));
  if (!fn?.params?.[0]?.name) return false;
  if (!src.includes('export function __svgEditSample(key, from, to)')) {
    if (/\b__svgEdit(?:Time|Sample|Previous)\b/.test(src)) return false;
    const clock=fn.params[0].name;
    const body=fn.body;
    const prefix='\n  const __svgEditPrevious = __svgEditTime;\n  __svgEditTime = '+clock+';\n  try {\n';
    const suffix='\n  } finally { __svgEditTime = __svgEditPrevious; }\n';
    if (body.type==='BlockStatement') {
      edits.push(range(files,entry,body.start+1,body.start+1,prefix));
      edits.push(range(files,entry,body.end-1,body.end-1,suffix));
    } else {
      edits.push(range(files,entry,body.start,body.start,'{'+prefix+'    return ('));
      edits.push(range(files,entry,body.end,body.end,');'+suffix+'}'));
    }
    const initial=src.startsWith('#!')?src.indexOf('\n')+1:0;
    edits.push(range(files,entry,initial,initial,
      'let __svgEditTime;\nexport function __svgEditSample(key, from, to) {\n'+
      '  if (key === null) return __svgEditTime >= from && __svgEditTime < to;\n'+
      '  return __svgEditTime;\n}\n'));
  }
  if (file!==entry) {
    let ref=path.relative(path.dirname(file),entry).split('/').map(encodeURIComponent).join('/');
    if (!ref.startsWith('.')) ref='./'+ref;
    const link='import { __svgEditSample } from '+JSON.stringify(ref)+';\n';
    if (!files[file].includes(link)) {
      if (/\b__svgEditSample\b/.test(files[file])) return false;
      const initial=files[file].startsWith('#!')?files[file].indexOf('\n')+1:0;
      edits.push(range(files,file,initial,initial,link));
    }
  }
  return true;
}

function activeInWindow(call,{window,invocation}) {
  let gate=call.arguments[7];
  if (gate?.operator==='&&' && gate.left?.callee?.name==='__svgEditIn') {
    if (gate.left.arguments[0]?.value!==invocation?.key) return false;
    gate=gate.right;
  }
  if (!gate) return true;
  return !window || (gate.arguments?.[1]?.value===window.start && gate.arguments?.[2]?.value===window.end);
}

function branchInput(call) {
  if (call?.type!=='CallExpression' || call.callee.type!=='ArrowFunctionExpression' ||
      call.callee.body.callee?.name!=='__svgEdit') return;
  const params=call.callee.params;
  if (params.at(-1)?.name==='__svgEditInput' && params.length===call.arguments.length &&
      (params.length===1 || params.length===2 && params[0].name==='__svgEditArgument')) return call.arguments.at(-1);
}

function wrapsFragment(call,source) {
  return call?.type==='CallExpression' && (call.callee.name==='__svgEdit' || !!branchInput(call)) &&
    !!existingHelper(source);
}

function wrappers(source,offset) {
  const route=syntaxAt(parse(source),offset);
  const scope=route.findLast(n=>branchInput(n)?.start<=offset && offset<branchInput(n).end);
  const result=route.filter(n=>n.type==='CallExpression' &&
    n.callee.name==='__svgEdit' && n.arguments.length>=5 &&
    n.arguments[0].start<=offset && offset<n.arguments[0].end);
  for (let n=scope?.callee.body;n?.callee?.name==='__svgEdit';n=n.arguments[0]) result.push(n);
  return result;
}

function animationPrefix(property,sample) {
  const transforms={
    transform:sample,
    'transform.translate':'"translate(" + ('+sample+' ?? [0, 0]) + ")"',
    'transform.x':'"translate(" + ('+sample+' ?? 0) + " 0)"',
    'transform.y':'"translate(0 " + ('+sample+' ?? 0) + ")"',
    'transform.rotation':'"rotate(" + ('+sample+' ?? 0) + ")"',
    'transform.scale':'"scale(" + ('+sample+' ?? 1) + ")"'
  };
  return Object.hasOwn(transforms,property)?transforms[property]:null;
}

function unwrapAnimation(mod,call,sample,property,edits) {
  const {file,text:src}=mod;
  const [child,,attrs,prefix,convert]=call.arguments;
  if (convert?.value!==false || attrs?.type!=='ObjectExpression') return false;
  const target=attrs.properties.length===1 && prefix?.value===null ? attrs.properties[0].value :
    !attrs.properties.length ? prefix : null;
  if (!target || sample.start<target.start || sample.end>target.end || call.arguments.length>11) return false;
  // Removing the final key may remove exactly the composition we added. A
  // surrounding author expression must not disappear with the sampler.
  if (target===prefix) {
    if (src.slice(prefix.start,prefix.end)!==animationPrefix(property,src.slice(sample.start,sample.end))) return false;
  } else if (target!==sample) {
    const key=attrs.properties[0].key;
    if ((key.name??key.value)!=='style' || target.operator!=='+' || target.left.operator!=='+' ||
        target.left.right!==sample || typeof target.left.left.value!=='string' || typeof target.right.value!=='string')
      return false;
  }
  const files={[file]:src};
  let from=call.start, to=call.end;
  let restored=src.slice(child.start,child.end);
  if (child.name==='__svgEditInput') {
    const scope=syntaxAt(mod.ast,call.start).find(n=>branchInput(n) && n.callee.body===call);
    if (scope) {
      from=scope.start;
      to=scope.end;
      const input=branchInput(scope);
      restored=src.slice(input.start,input.end);
    }
  } else if ((child.type==='TemplateLiteral'||child.type==='Literal')) {
    const q=src[child.start];
    if (q==='`' && src.slice(from-2,from)==='${' && src[to]==='}') {
      from-=2; to++; restored=restored.slice(1,-1);
    } else if (src.slice(from-4,from)===q+' + ' && src.slice(to,to+4)===' + '+q) {
      from-=4; to+=4; restored=restored.slice(1,-1);
    }
  }
  edits.push(range(files,file,from,to,restored));
  return true;
}

function composeAnimation({files,entry,binding,property,call,edits}) {
  if (!binding?.canAnimate || !validSpan(files[binding.file],binding) || !clockEdits(files,entry,binding.file,edits))
    return deny('无法隔离入口时间与局部时间');
  // Older projects may expose only a gate and a keyed evaluator. Keep
  // those calls untouched and use the existing lexical time for new keys.
  const src=files[entry];
  const prior=src.includes('export function __svgEditSample(key, from, to)') && !src.includes('  return __svgEditTime;');
  let time='__svgEditSample()';
  if (prior) {
    if (entry!==binding.file || !src.includes('let __svgEditTime;')) return deny('尚未证明此模块的渲染时间');
    time='__svgEditTime';
  }
  const sample=call(time);
  const prefix=animationPrefix(property,sample);
  const attrs=prefix?'{}':binding.inline ?
    '{style:'+JSON.stringify(binding.inline.before)+' + '+sample+' + '+JSON.stringify(binding.inline.after)+'}' :
    '{'+JSON.stringify(property)+': '+sample+'}';
  if (!editCall(files,binding,attrs,prefix??'null',false,edits)) return deny('无法安全组合动画与原函数');
  return {ok:true,edits,keyframeCount:1};
}

// A conversion changes the emitted tag, never the original tag or its caller.
// Only the isolated trace copy receives this extra instruction. The marker
// changes when (and only when) the verified conversion actually executes.
function traceConversions(snapshot,attribute) {
  const modules=Object.entries(snapshot.files).filter(([file,text])=>/\.m?js$/i.test(file) &&
    typeof text==='string' && existingHelper(text));
  if (!modules.length) return;
  const targets=new Set();
  for (const [,text] of modules) {
    const ast=parse(text);
    if (ast) walkScript(ast,call=>{
      if (call.type==='CallExpression' && call.callee.name==='__svgEdit' && call.arguments[4]?.value===true)
        targets.add(call.arguments[1]?.value);
    });
  }
  if (!targets.size) return;
  const aliases={};
  const table=snapshot.originTable;
  for (const item of table.slice()) {
    if (!targets.has(item.tag)) continue;
    aliases[item.index]=table.length;
    table.push({...item,tag:'path',convertedFrom:item.tag,sourceIndex:item.index,index:table.length});
  }
  const code='if (convert) open=open.replace(/( '+attribute+'=["\\x27])(\\d+)/,(_,prefix,id)=>prefix+('+
    JSON.stringify(aliases)+'[id]??id));\n  ';
  for (const [file,text] of modules) {
    const helper=existingHelper(text);
    const traced=helper.replace("let extra='';",code+"let extra='';");
    snapshot.files[file]=text.replace(helper,()=>traced);
  }
}

function planExpression({ files, file, start, end, replacement, expected, template=false, field }) {
  if (field) {
    validateReplacement(field,replacement);
    return {ok:true,edits:[range(files,file,start,end,replacement)]};
  }
  const src = files[file];
  if (typeof src !== 'string') {
    return { ok: false, reason: `未找到目标源文件: ${file}` };
  }
  if (!Number.isInteger(start) || !Number.isInteger(end) || start < 0 || end < start || end > src.length) {
    return { ok: false, reason: '表达式源码区间无效或已过期，请刷新后重试' };
  }
  if (typeof replacement !== 'string' || !replacement.trim()) {
    return { ok: false, reason: '表达式不能为空' };
  }
  const before = src.slice(start, end);
  if (before !== expected) return {ok:false,reason:'表达式已变化，请刷新后重试'};
  if (before === replacement) return {ok:false,reason:'表达式未变化'};
  if (template) {
    if (src[start-1]!==src[end] || !validTemplate(replacement,src[start-1],acorn))
      return {ok:false,reason:'模板修改必须保留原属性边界'};
    return {ok:true,edits:[{file,start,end,before,after:replacement}]};
  }
  // Parse the replacement in its own pair of delimiters. A syntactically valid
  // file could otherwise contain an extra interpolation, argument or statement.
  try {
    if (/\.(?:html?|svg)$/i.test(file) && /<\/script\b|\]\]>/i.test(replacement)) throw Error();
    const text = '(' + replacement + '\n)';
    const {body} = acorn.parse(text,{ecmaVersion:'latest',sourceType:'module',preserveParens:true});
    const node = body[0]?.expression;
    if (body.length !== 1 || node?.type !== 'ParenthesizedExpression' || node.end !== text.length ||
        node.expression.type === 'SequenceExpression') throw Error();
  } catch {
    return {ok:false,reason:'请输入单个有效的 JavaScript 表达式，不能越过原属性边界'};
  }
  return {ok:true,edits:[{file,start,end,before,after:replacement}]};
}

module.exports={planGeometry,workspaceRevision,planExpression,sourceHint,applyRanges,resolveBinding,planAttributes,composeAnimation,unwrapAnimation,traceConversions,branchInput,clockEdits,wrapsFragment};
