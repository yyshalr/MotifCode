'use strict';

const {createHash}=require('node:crypto');
const {walkScript,sourceIndex,callable,fieldName:keyOf}=require('./runtime/engine/source-graph.cjs');
const {syntaxAt,resolveElementSpan,clockIsStable,extractTemplateExpr}=require('./layer-ops.cjs');
const {sourceLocation,readAttrSpan,inlineDeclarations,inferValueType,cssTransformActive}=require('./source-proof.cjs');
const {composeAnimation,unwrapAnimation,branchInput,wrapsFragment}=require('./source-translator.cjs');
const {editSequence}=require('./keyframe-sequence.cjs');

const deny=reason=>({ok:false,reason,previewOnly:true});
const slice=(mod,n)=>mod.text.slice(n.start,n.end);
const patch=(mod,start,end,after)=>({file:mod.file,start,end,before:mod.text.slice(start,end),after});
const cache=new WeakMap();

function transformList(text) {
  if (typeof text !== 'string') return null;
  const arity = {translate:[1,2],scale:[1,2],rotate:[1,3],matrix:[6],skewX:[1],skewY:[1]};
  const list = [];
  let end = 0;
  for (const match of text.matchAll(/([A-Za-z]+)\s*\(([^()]*)\)/g)) {
    const gap = text.slice(end,match.index).trim();
    const name = match[1];
    if ((gap && (!list.length || gap !== ',')) || !Object.hasOwn(arity,name)) return null;
    const args = match[2].trim().split(/\s*,\s*|\s+/);
    if (!arity[name].includes(args.length) ||
        args.some(v=>!/^[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[-+]?\d+)?$/i.test(v) || !Number.isFinite(Number(v)))) return null;
    list.push({name,values:args.map(Number)});
    end = match.index + match[0].length;
  }
  return list.length && !text.slice(end).trim() ? list : null;
}

// This pure function is emitted verbatim into the same JS module as its
// caller. There is no player, metadata file or privileged execution context.
function sampleMotion(sequence, time, fallback) {
  function color(value) {
    const s=String(value).trim();
    if (/^#[0-9a-f]{6}([0-9a-f]{2})?$/i.test(s))
      return [1,3,5,7].map(i=>i===7 ? (s.length===9 ? parseInt(s.slice(i),16)/255 : 1) : parseInt(s.slice(i,i+2),16));
    const rgb=s.match(/^rgba?\(([^)]+)\)$/i)?.[1].split(',').map(Number);
    if (rgb?.length===3) rgb.push(1);
    if (rgb?.length===4 && rgb.every(Number.isFinite)) return rgb;
  }
  function cubic(a,b,c,d,u) {
    const s=1-u;
    return s*s*s*a+3*s*s*u*b+3*s*u*u*c+u*u*u*d;
  }
  function solve(x1,x2,x) {
    let u=x;
    for (let i=0;i<8;i++) {
      const s=1-u, gap=cubic(0,x1,x2,1,u)-x;
      if (Math.abs(gap)<1e-9) return u;
      const slope=3*s*s*x1+6*s*u*(x2-x1)+3*u*u*(1-x2);
      if (Math.abs(slope)<1e-9) break;
      u-=gap/slope;
      if (u<=0 || u>=1) break;
    }
    let lo=0,hi=1;
    for (let i=0;i<40;i++) {
      u=(lo+hi)/2;
      if (cubic(0,x1,x2,1,u)<x) lo=u;
      else hi=u;
    }
    return u;
  }
  const keys=sequence.keys.filter(k=>!k.muted).sort((a,b)=>a.t-b.t);
  if (!keys.length || time==null) return fallback;
  if (time<=keys[0].t) return keys[0].v;
  if (time>=keys[keys.length-1].t) return keys[keys.length-1].v;
  let i=0;
  while (i+1<keys.length && keys[i+1].t<=time) i++;
  const a=keys[i],b=keys[i+1],dt=b.t-a.t,x=(time-a.t)/dt;
  if (time===a.t || a.outInterp==='hold') return a.v;
  const lo=a.outInterp==='linear', li=b.inInterp==='linear';
  function tween(from,to) {
    const dv=to-from;
    if (lo && li) return from+dv*x;
    const influence=v=>Math.max(.001,Math.min(1,v??1/3));
    const i0=influence(lo?1/6:a.outEase?.influence), i1=influence(li?1/6:b.inEase?.influence);
    const s0=lo ? dv/dt : (a.outEase?.speed??0), s1=li ? dv/dt : (b.inEase?.speed??0);
    return cubic(from,from+s0*i0*dt,to-s1*i1*dt,to,solve(i0,1-i1,x));
  }
  if (typeof a.v==='number' && typeof b.v==='number') return tween(a.v,b.v);
  const f=tween(0,1), lerp=(n,m)=>n+(m-n)*f;
  if (sequence.valueType==='color') {
    const ca=color(a.v),cb=color(b.v);
    if (ca && cb) {
      const channels=ca.slice(0,3).map((n,i)=>Math.max(0,Math.min(255,Math.round(lerp(n,cb[i])))));
      const alpha=lerp(ca[3],cb[3]);
      return alpha>=1 ? '#'+channels.map(n=>n.toString(16).padStart(2,'0')).join('') :
        'rgba('+channels.join(',')+','+alpha+')';
    }
  }
  if (sequence.valueType==='path') {
    const tokens=s=>String(s).match(/[a-zA-Z]|[-+]?(?:\d+\.?\d*|\.\d+)(?:e[-+]?\d+)?/gi)??[];
    const from=tokens(a.v),to=tokens(b.v);
    if (!from.length || from.length!==to.length) return a.v;
    const output=[];
    for (const [j,n] of from.entries()) {
      const m=to[j];
      if (Number.isFinite(+n) && Number.isFinite(+m)) output.push(String(lerp(+n,+m)));
      else if (n===m) output.push(n);
      else return a.v;
    }
    return output.join(' ');
  }
  if (sequence.valueType==='transform') {
    const from=transformList(a.v),to=transformList(b.v);
    if (!from || from.length!==to?.length) return a.v;
    const output=[];
    for (const [j,{name,values}] of from.entries()) {
      if (name!==to[j].name || values.length!==to[j].values.length) return a.v;
      const args=values.map((v,k)=>lerp(v,to[j].values[k]));
      output.push(name+'('+args.join(' ')+')');
    }
    return output.join(' ');
  }
  if (Array.isArray(a.v) && Array.isArray(b.v) && a.v.length===b.v.length)
    return a.v.map((n,j)=>lerp(n,b.v[j]));
  return a.v;
}

const samplerText=sampleMotion.toString().replace("  if (sequence.valueType==='transform') {",
  "  if (sequence.valueType==='transform') {\n"+transformList.toString().replace(/^/gm,'    '));

// Compare executable syntax for an inline sampler. Source equality is only
// required to remove the helper itself, so author comments survive edits.
const reference=sourceIndex({'sample.js':samplerText}).moduleFor('sample.js');
const recognized=new WeakMap();
function samplerDigest(mod,fn) {
  if (fn?.type!=='FunctionDeclaration' || fn.async || fn.generator || !fn.id) return;
  if (recognized.has(fn)) return recognized.get(fn);
  // Compare executable syntax modulo consistent local renaming. Each use
  // resolves to a lexical declaration, including shadows. Property names,
  // external bindings, operators, literals and control flow remain exact.
  const slots=new Map();
  const text=JSON.stringify(fn,(key,node)=>{
    if (key==='start' || key==='end' || key==='raw') return;
    if (node?.type!=='Identifier') return node;
    const p=mod.parents.get(node);
    if (!p.computed && (p.key===node || p.property===node)) return ['property',node.name];
    const b=mod.lookup(node);
    if (!b) return ['global',node.name];
    if (b.ambiguous || b.id.start<fn.start || b.id.end>fn.end) return ['external',node.name];
    if (!slots.has(b)) slots.set(b,slots.size);
    return [b.id===node?'declaration':'reference',slots.get(b)];
  });
  const digest=createHash('sha256').update(text).digest('hex');
  recognized.set(fn,digest);
  return digest;
}
const samplerVersion=samplerDigest(reference,reference.ast.body[0]);
// The earlier helper rounded interpolation. Keep recognizing its actual
// consumers, but never upgrade a user's running code during an inspection.
const legacyVersion='e5796f2f6d46ba4e1a34eb91d206de62c96808414a642b8723557e3b6f2103b1';
function isSampler(mod,fn) {
  const digest=samplerDigest(mod,fn);
  return digest===samplerVersion || digest===legacyVersion;
}

function fieldMap(node) {
  if (node?.type!=='ObjectExpression') return;
  const map=new Map();
  for (const p of node.properties) {
    if (p.type!=='Property' || p.kind!=='init' || p.method || keyOf(p)==null || map.has(keyOf(p))) return;
    map.set(keyOf(p),p.value);
  }
  return map;
}

function literal(node) {
  if (!node) return;
  if (node.type==='Literal' && !node.regex && !node.bigint) return node.value;
  if (node.type==='UnaryExpression' && /^(?:\+|-)$/.test(node.operator) && Number.isFinite(node.argument.value))
    return node.operator==='-' ? -node.argument.value : node.argument.value;
  if (node.type==='ArrayExpression') {
    const values=node.elements.map(literal);
    if (!values.includes(undefined)) return values;
  }
  const fields=fieldMap(node);
  if (fields) return Object.fromEntries([...fields].map(([k,n])=>[k,literal(n)]));
}

// Derive a lexical renderer clock at an attribute, following a single
// statically bound invocation. A local offset is not an entry clock.
function clockAt(index,entry,mod,at,trail=new Set()) {
  if (trail.has(at)) return;
  trail.add(at);
  const entryPoint=index.exported(entry,'frameSVG');
  for (let n=at;n;n=mod.parents.get(n)) {
    if (!callable(n)) continue;
    if (n===entryPoint?.node) {
      const clock=n.params[0];
      if (clock?.type==='Identifier' && mod.lookup(at,clock.name)?.id===clock && clockIsStable(n,clock.name,null,true))
        return {name:clock.name};
      return;
    }
    const immediate=mod.parents.get(n);
    if (n.type==='ArrowFunctionExpression' && !n.async && n.params.length===1 && n.params[0].type==='Identifier' &&
        immediate?.type==='CallExpression' && immediate.callee===n && !immediate.optional && immediate.arguments.length===1) {
      const root=entryPoint?.node, outer=root?.params?.[0], param=n.params[0];
      const input=outer?.type==='Identifier' && mod.lookup(outer);
      const inner=mod.lookup(param);
      if (!input || input.written || input.ambiguous || !inner || inner.written || inner.ambiguous ||
          mod.lookup(at,param.name)!==inner || n.start<root.start || n.end>root.end) return;
      const local=require('./placement-source.cjs').formula(mod,immediate.arguments[0],input);
      if (!local || local.period || !(local.rate>0)) return;
      const {origin,offset,rate}=local;
      return {name:param.name,local:{origin,offset,rate}};
    }
    const uses=n.id && mod.lookup(n.id)?.uses;
    if (uses?.length!==1) return;
    const [use]=uses,call=mod.parents.get(use);
    if (call.type!=='CallExpression' || call.callee!==use || call.arguments.some(a=>a.type==='SpreadElement') ||
        call.start>=n.start && call.end<=n.end) return;
    const outer=clockAt(index,entry,mod,call,trail);
    const arg=outer && call.arguments.findIndex(a=>a.type==='Identifier' && a.name===outer.name);
    const param=n.params[arg];
    if (param?.type==='Identifier' && mod.lookup(at,param.name)?.id===param && clockIsStable(n,param.name))
      return {...outer,name:param.name};
    return;
  }
}


function sequenceAt(mod,node,descriptor) {
  if (node?.type!=='ArrayExpression' || !node.elements.length) return;
  const first=fieldMap(node.elements[0]);
  const timeField=first?.has('t')?'t':'time',valueField=first?.has('v')?'v':'value';
  const stops=[], ids=new Set();
  for (const [i,element] of node.elements.entries()) {
    const fields=fieldMap(element);
    if (!fields) return;
    const t=literal(fields.get(timeField)),v=literal(fields.get(valueField));
    if (!Number.isFinite(t) || t<0 || i && stops[i-1].t>=t ||
        !(Number.isFinite(v) || typeof v==='string' || Array.isArray(v) && v.length===2 && v.every(Number.isFinite))) return;
    const key=literal(element);
    const id=key.id??'key-'+i;
    if (typeof id!=='string' || !id.trim() || ids.has(id)) return;
    ids.add(id);
    stops.push({...key,t,v,id});
  }
  const fields=fieldMap(descriptor);
  const info={};
  for (const field of ['layerId','layerLabel','property','permanentId','valueType','trackId'])
    if (fields?.has(field)) info[field]=literal(fields.get(field));
  return {mod,node,stops,timeField,valueField,info};
}

// Ignore returns after unconditional exits and branches with literal guards.
function returned(statement,visit,constant=literal) {
  if (!statement || callable(statement)) return false;
  switch (statement.type) {
    case 'ThrowStatement': return true;
    case 'ReturnStatement': visit(statement.argument); return true;
    case 'BlockStatement': return statement.body.some(s=>returned(s,visit,constant));
    case 'IfStatement': {
      const value=constant(statement.test);
      if (value!==undefined) return returned(value?statement.consequent:statement.alternate,visit,constant);
      const yes=returned(statement.consequent,visit,constant), no=returned(statement.alternate,visit,constant);
      return yes && no;
    }
    default: return false;
  }
}

// Follow a sampled value to its literal stops. Parameter environments are
// local to a call. Identifiers resolve to declarations, never spelling alone.
function resolveSequence(expression,mod,index) {
  const visits=new WeakMap(), candidates=new Map();
  let budget=600;
  function resolve(current,n,env,trail=new Set()) {
    if (!n || trail.has(n) || --budget<0) return;
    trail.add(n);
    if (n.type==='ChainExpression') return resolve(current,n.expression,env,trail);
    if (n.type==='Identifier') {
      const binding=current.lookup(n);
      if (!binding || binding.written || binding.ambiguous) return;
      if (env.has(binding)) return env.get(binding);
      if (binding.from) return index.resolve(current,n);
      return resolve(current,binding.init,env,trail);
    }
    if (n.type==='MemberExpression') {
      const object=resolve(current,n.object,env,new Set(trail));
      const key=n.computed ? literal(resolve(current,n.property,env,new Set(trail))?.node) : keyOf(n);
      if (key==null) return;
      const value=fieldMap(object?.node)?.get(key);
      if (!value) return index.resolve(current,n);
      const resolved=resolve(object.mod,value,env,trail);
      if (resolved?.node.type==='ArrayExpression') return {...resolved,descriptor:object.node};
      return resolved;
    }
    return {mod:current,node:n};
  }

  function constant(current,n,env) {
    if (n?.type==='UnaryExpression' && n.operator==='!') {
      const value=constant(current,n.argument,env);
      return value===undefined ? undefined : !value;
    }
    return literal(resolve(current,n,env)?.node);
  }

  // Only dependencies of the return value count. Unused tables, unrelated
  // calls and incidental time-varying arithmetic are not keyframes.
  function follow(current,n,env,read) {
    if (!n || --budget<0) return;
    if (!visits.has(env)) visits.set(env,new Set());
    const seen=visits.get(env);
    if (seen.has(n)) return;
    seen.add(n);
    if (n.type==='ChainExpression') return follow(current,n.expression,env,read);
    if (n.type==='MemberExpression') {
      const field=keyOf(n);
      const valueRead=read || field==='v' || field==='value';
      const hit=valueRead && resolve(current,n.object,env);
      if (hit?.node?.type==='ArrayExpression') {
        const seq=sequenceAt(hit.mod,hit.node,hit.descriptor);
        if (seq) candidates.set(hit.node,seq);
      }
      follow(current,n.object,env,valueRead);
    } else if (n.type==='Identifier') {
      const b=current.lookup(n);
      if (b && !b.written && !b.ambiguous) {
        const input=env.get(b);
        if (input) follow(input.mod,input.node,env,read);
        else follow(current,b.init,env,read);
      }
    } else if (n.type==='CallExpression') {
      if (n.callee.type==='MemberExpression' && ['filter','sort','slice','find','findLast','at','toSorted'].includes(keyOf(n.callee))) {
        follow(current,n.callee,env,read);
        return;
      }
      const target=resolve(current,n.callee,env);
      const fn=target?.node;
      if (!callable(fn) || fn.async || fn.generator) return;
      const next=new Map(env);
      for (const [i,p] of fn.params.entries()) if (p.type==='Identifier') {
        const value=resolve(current,n.arguments[i],env);
        if (value) next.set(target.mod.lookup(p),value);
      }
      if (fn.expression) follow(target.mod,fn.body,next,read);
      else returned(fn.body,part=>follow(target.mod,part,next,read),test=>constant(target.mod,test,next));
    } else if (n.type==='ConditionalExpression') {
      const result=constant(current,n.test,env);
      if (result===undefined || result) follow(current,n.consequent,env,read);
      if (result===undefined || !result) follow(current,n.alternate,env,read);
    } else if (n.type==='LogicalExpression') {
      const lhs=constant(current,n.left,env);
      if (lhs===undefined) follow(current,n.left,env,read);
      if (lhs===undefined || (n.operator==='??' ? lhs===null : n.operator==='&&' ? !!lhs : !lhs))
        follow(current,n.right,env,read);
    } else if (n.type==='BinaryExpression') {
      follow(current,n.left,env,read);
      follow(current,n.right,env,read);
    } else if (n.type==='SequenceExpression') follow(current,n.expressions.at(-1),env,read);
  }
  const call=expression.type==='Identifier' ? index.resolve(mod,expression) : {mod,node:expression};
  if (call?.node.type!=='CallExpression') return;
  const target=index.resolve(call.mod,call.node.callee);
  if (!callable(target?.node)) return;
  follow(call.mod,call.node,new Map(),false);
  if (candidates.size!==1 || budget<0) return;
  const [seq]=candidates.values();
  const fn=target.node;
  const owned=mod===target.mod && call.node===expression && isSampler(mod,fn) &&
    fieldMap(expression.arguments[0])?.get('keys')===seq.node;
  if (owned) return {...seq,expression,consumer:mod,fn,owned,curves:true,call,target};
  const clocks=[],fields=new Set();
  let step=false;
  walkScript(fn.body,n=>{
    if (n.type==='MemberExpression') fields.add(keyOf(n));
    if (n.type==='CallExpression' && n.callee.type==='MemberExpression' && ['findLast','find'].includes(keyOf(n.callee))) step=true;
    if (n.type!=='BinaryExpression' || !['<','>','<=','>='].includes(n.operator)) return;
    for (const [field,time] of [[n.left,n.right],[n.right,n.left]]) {
      if (field.type==='MemberExpression' && keyOf(field)===seq.timeField) clocks.push(time);
    }
  });
  if (!fields.has(seq.valueField) || !clocks.length && seq.stops.length>1) return;
  // Looking up surrounding stops is also common in continuous samplers.
  // A hold requires returning the chosen stop directly, without arithmetic.
  if (step) {
    const check=n=>{
      if (n?.type==='Identifier') n=target.mod.lookup(n)?.init;
      if (n?.type==='ChainExpression') n=n.expression;
      if (n?.type!=='MemberExpression' || keyOf(n)!==seq.valueField) step=false;
    };
    if (fn.expression) check(fn.body);
    else returned(fn.body,check);
  }
  const curves=fields.has('outInterp') && fields.has('inInterp') && fields.has('outEase') && fields.has('inEase');
  return {...seq,expression,consumer:mod,fn,owned,call,target,clocks,step,curves};
}

function directExpressions(mod,template,add) {
  if (mod.parents.get(template)?.type==='TaggedTemplateExpression') return;
  let start=-1;
  for (const [i,expr] of template.expressions.entries()) {
    const raw=template.quasis[i].value.raw;
    const last=raw.lastIndexOf('<');
    if (last>=0) start=template.quasis[i].end-(raw.length-last);
    if (start<0 || !/^(?:Identifier|CallExpression)$/.test(expr.type)) continue;
    const before=template.quasis[i].end, after=template.quasis[i+1].start;
    const attr=/\s([\w:.-]+)\s*=\s*["']$/.exec(raw);
    const inline=/(?:\bstyle\s*=\s*["']|;)\s*([\w-]+)\s*:\s*$/.exec(raw);
    const following=template.quasis[i+1].value.raw;
    const prefix=attr?.[1]==='transform' && following.startsWith(' ') &&
      expr.type==='CallExpression' && expr.arguments.length===2 && privateSampler(mod,expr);
    if (!attr && !inline || !prefix && !/^\s*(?:["']|;|!important)/.test(following)) continue;
    const open=mod.text.slice(start,before);
    const id=/\s(?:id|data-layer)\s*=\s*(["'])([^"'$]+)\1/.exec(open)?.[2];
    add(expr,{property:(attr??inline)[1],id,start,before,after,inline:!!inline,prefix,
      matches:n=>n.hint.file===mod.file && n.hint.start<=before && after<=n.hint.end});
  }
}

function wrapperExpressions(mod,call,input,add) {
  const [fragment,tag,attrs,prefix,,member,,condition,selector]=call.arguments;
  const guarded=condition?.operator==='&&' && condition.left?.callee?.name==='__svgEditIn';
  const gate=guarded?condition.right:condition;
  if (!fragment || !tag?.value || !attrs || !prefix || !wrapsFragment(call,mod.text)) return;
  let inner=input??fragment;
  while (inner?.callee?.name==='__svgEdit') inner=inner.arguments[0];
  const indexed=member?.value!=null;
  const matches=node=>{
    const {hint}=node;
    if (guarded && !hint.calls.some(c=>c.stableKey===condition.left.arguments[0]?.value)) return false;
    if (selector && (indexed ? JSON.stringify([hint.origin?.convertedFrom??node.tag]) :
        hint.member?.selector??hint.origin?.selector)!==selector.value) return false;
    if ((node.tag!==tag.value && hint.origin?.convertedFrom!==tag.value) || (indexed && hint.iterationIndex!==member.value)) return false;
    if (indexed || inner.type==='TemplateLiteral' || inner.type==='Literal') {
      if (hint.file===mod.file && inner.start<=hint.start && inner.end>=hint.end) return true;
    }
    return hint.calls.some(c=>(indexed || c.kind==='call') && c.file===mod.file &&
        (indexed && c.iterationName && inner.start<=c.start && c.end<=inner.end || c.start===inner.start && c.end===inner.end));
  };
  function visit(property,value) {
    walkScript(value,n=>{
      if (n.type==='CallExpression') {
        add(n,{property,matches,wrapper:call,gate,inner});
        return false;
      }
    });
  }
  for (const [property,value] of fieldMap(attrs)??[]) visit(property,value);
  if (prefix.type!=='Literal') visit('transform',prefix);
}

// A sampled table can escape through ordinary arithmetic or an alias, entirely
// outside another animated attribute. Index lexical reads, including imports,
// once per immutable set of files. Never treat a missing frame as a missing use.
function sequenceReads(files,index) {
  const reads=new Map();
  for (const file of Object.keys(files)) {
    if (!/\.m?js$/i.test(file)) continue;
    const mod=index.moduleFor(file);
    if (!mod) continue;
    walkScript(mod.ast,n=>{
      if (n.type!=='Identifier' && n.type!=='MemberExpression') return;
      if (n.type==='Identifier' && !mod.lookup(n)?.uses.includes(n)) return;
      const target=index.resolve(mod,n)?.node;
      if (!target || !callable(target) && !['ArrayExpression','ObjectExpression','CallExpression'].includes(target.type)) return;
      if (!reads.has(target)) reads.set(target,[]);
      reads.get(target).push({mod,n});
    });
  }
  return reads;
}
const readMethods=new Set(['find','findLast','findIndex','findLastIndex','at','filter','map','reduce','reduceRight',
  'some','every','slice','concat','join','includes','indexOf','lastIndexOf','toSorted','toReversed','toSpliced',
  'charAt','charCodeAt','substring','startsWith','endsWith','replace','replaceAll','split','trim','match','matchAll',
  'padStart','padEnd','toLowerCase','toUpperCase','toString','toFixed','toPrecision','test','exec']);
const callbacks=new Set(['find','findLast','findIndex','findLastIndex','filter','map','reduce','reduceRight','some','every','sort','toSorted']);

// A helper that publishes sampled state is a second consumer even if the
// value never appears in the DOM. Unknown calls cannot certify a private read.
function writesOutside(index,mod,fn,seen=new Set()) {
  if (seen.has(fn)) return false;
  seen.add(fn);
  const local=n=>n?.type==='Identifier' && mod.lookup(n);
  const inside=b=>b && fn.start<=b.id.start && b.id.end<=fn.end;
  function fresh(n) {
    const b=local(n);
    if (b && inside(b) && !b.written) n=b.init;
    return n?.type==='ArrayExpression' || n?.type==='ObjectExpression' ||
      n?.type==='CallExpression' && n.callee.type==='MemberExpression' && ['slice','filter','map','toSorted','toReversed'].includes(keyOf(n.callee));
  }
  function isScalarConversion(identifier) {
    // An immutable alias is safe only if the final name is an unshadowed
    // scalar builtin. Parameters, mutable bindings and cycles remain opaque.
    const seen=new Set();
    while (identifier?.type==='Identifier' && !seen.has(identifier)) {
      seen.add(identifier);
      const binding=local(identifier);
      if (!binding) return ['Number','String','Boolean','parseInt','parseFloat','isFinite','isNaN'].includes(identifier.name);
      if (binding.kind!=='const' || binding.ambiguous || binding.written) break;
      identifier=binding.init;
    }
    return false;
  }
  // A scalar callback can invoke an object's valueOf. Only accept map on
  // fresh string fields, including a capture from a literal regular expression.
  function stringFields(split) {
    const method=(n,key)=>n?.type==='CallExpression' && n.callee.type==='MemberExpression' && keyOf(n.callee)===key;
    if (!method(split,'split') || split.arguments.length!==1 || typeof split.arguments[0].value!=='string') return false;
    let n=split.callee.object;
    const visited=new Set();
    function dereference() {
      while (n?.type==='Identifier' && !visited.has(n)) {
        visited.add(n);
        const b=local(n);
        if (b?.kind!=='const' || !inside(b) || b.written || b.ambiguous) return;
        n=b.init;
      }
    }
    dereference();
    if (n?.type==='MemberExpression' && n.computed && Number.isInteger(n.property.value) && n.property.value>=0) {
      n=n.object;
      dereference();
      if (!method(n,'match') || n.arguments.length!==1 || !n.arguments[0].regex) return false;
      n=n.callee.object;
      dereference();
    }
    if (method(n,'trim')) { n=n.callee.object; dereference(); }
    return typeof n?.value==='string' || n?.type==='TemplateLiteral' ||
      n?.type==='CallExpression' && n.callee.type==='Identifier' && n.callee.name==='String' && !local(n.callee);
  }
  function publishes(n) {
    const helper=index.resolve(mod,n.callee);
    if (callable(helper?.node)) return writesOutside(index,helper.mod,helper.node,seen);
    const {callee}=n;
    if (callee.type==='Identifier') return !isScalarConversion(callee);
    if (callee.type!=='MemberExpression') return true;
    const method=keyOf(callee),receiver=callee.object;
    if (receiver.type==='Identifier' && !local(receiver)) {
      if (receiver.name==='Math' && method && method!=='random') return false;
      if (receiver.name==='Number' && ['isFinite','isNaN','isInteger','parseFloat','parseInt'].includes(method)) return false;
      if (receiver.name==='Array' && method==='isArray') return false;
      if (receiver.name==='Object' && ['keys','values','entries','hasOwn'].includes(method)) return false;
      if (receiver.name==='Object' && method==='assign') return !fresh(n.arguments[0]);
    }
    if (callbacks.has(method) && n.arguments[0]) {
      if (method==='map' && isScalarConversion(n.arguments[0]) && stringFields(receiver)) return false;
      const callback=index.resolve(mod,n.arguments[0]);
      if (!callable(callback?.node) || writesOutside(index,callback.mod,callback.node,seen)) return true;
    }
    if (['push','pop','unshift','shift','sort','splice','reverse'].includes(method)) return !fresh(receiver);
    return !readMethods.has(method);
  }
  let escapes=false;
  walkScript(fn.body,n=>{
    if (escapes) return false;
    if (n.type==='AssignmentExpression' || n.type==='UpdateExpression' || n.operator==='delete')
      escapes=!inside(local(n.left??n.argument));
    if (n.type==='CallExpression') escapes=publishes(n);
    if (n.type==='NewExpression' || n.type==='TaggedTemplateExpression') escapes=true;
  });
  return escapes;
}

function otherConsumer(seq,reads,index) {
  const {node,fn,target,call,expression,consumer}=seq;
  if (writesOutside(index,target.mod,fn)) return true;
  const inside=(a,b)=>a.start<=b.start && b.end<=a.end;
  // Follow containing property tables as well as the array itself. Reads
  // through a sibling's distinct literal key have no edge to this sequence.
  let root=node, path=[];
  for (;;) {
    for (const {mod,n} of reads.get(root)??[]) {
      if (mod===target.mod && inside(fn,n) || mod===call.mod && inside(call.node,n)) continue;
      let ref=n,same=true;
      for (const name of path) {
        const parent=mod.parents.get(ref);
        if (parent?.type!=='MemberExpression' || parent.object!==ref || keyOf(parent)==null) break;
        if (keyOf(parent)!==name) { same=false; break; }
        ref=parent;
      }
      if (same) return true;
    }
    const field=seq.mod.parents.get(root);
    if (field?.type!=='Property' || field.value!==root) break;
    root=seq.mod.parents.get(field);
    path.unshift(keyOf(field));
  }
  for (const {mod,n} of reads.get(fn)??[]) {
    if (mod===call.mod && inside(call.node.callee,n)) continue;
    const invoke=mod.parents.get(n);
    // Resolve the other call under its own lexical argument environment.
    // A label, a fallback and a real table key can all be the same literal.
    if (invoke?.type==='CallExpression' && invoke.callee===n) {
      const other=resolveSequence(invoke,mod,index);
      if (other && other.node!==node) continue;
    }
    return true;
  }
  return (reads.get(call.node)??[]).some(({mod,n})=>mod!==consumer || n!==expression);
}

function sequenceClock(seq,index,entry) {
  if (seq.owned && seq.site.wrapper) return {direct:true};
  if (!seq.owned && !seq.clocks.length) return {fixed:true};
  const {mod,node}=seq.call;
  const clock=clockAt(index,entry??mod.file,mod,node);
  if (!clock) return;
  function parse(current,n,argument=false) {
    if (!n) return;
    if (n.type==='Identifier') {
      if (argument) return current===mod && n.name===clock.name ? (clock.local ? {local:clock.local} : {direct:true}) : undefined;
      const slot=seq.fn.params.indexOf(current.lookup(n)?.id);
      if (slot>=0) return parse(mod,node.arguments[slot],true);
    }
    if (n.type==='BinaryExpression' && n.operator==='%' && Number.isFinite(literal(n.right)) && literal(n.right)>0 &&
        parse(current,n.left,argument)?.direct) return {period:literal(n.right)};
  }
  if (seq.owned) return parse(mod,node.arguments[1],true);
  const all=seq.clocks.map(n=>parse(seq.target.mod,n));
  if (all[0] && all.every(c=>c && c.period===all[0].period)) return all[0];
}

function bindings(files) {
  if (cache.has(files)) return cache.get(files);
  const index=sourceIndex(files),all=[],uses=new Map();
  for (const [file,text] of Object.entries(files)) {
    if (!/\.m?js$/i.test(file) || typeof text!=='string' || !text.includes('${') && !text.includes('__svgEdit')) continue;
    const mod=index.moduleFor(file);
    if (!mod) continue;
    function add(expression,site) {
      const seq=resolveSequence(expression,mod,index);
      if (!seq) return;
      let property=site.property;
      if (site.wrapper && (property==='style' || property==='transform' && seq.info.property?.startsWith('transform.')))
        property=seq.info.property;
      if (!property || seq.info.property && seq.info.property!==property) return;
      const item={...seq,site,property};
      all.push(item);
      const prior=uses.get(seq.node);
      if (prior) prior.shared=item.shared=true;
      uses.set(seq.node,item);
    }
    const inputs=new WeakMap();
    walkScript(mod.ast,n=>{
      if (n.type==='TemplateLiteral') directExpressions(mod,n,add);
      if (n.type!=='CallExpression') return;
      const input=branchInput(n);
      if (input) for (let w=n.callee.body;w?.callee?.name==='__svgEdit';w=w.arguments[0]) inputs.set(w,input);
      if (n.callee.name==='__svgEdit') wrapperExpressions(mod,n,inputs.get(n),add);
    });
  }
  let reads;
  for (const item of all) if (!item.owned)
    item.shared ||= otherConsumer(item,reads??=sequenceReads(files,index),index);
  cache.set(files,all);
  return all;
}


function jsTracks(files,frame,entry) {
  const results=[];
  const nodes=frame?.byId && [...frame.byId.values()].filter(n=>n?.hint);
  for (const seq of bindings(files)) {
    const {site,info,mod,node,stops,property}=seq;
    if (frame && site.gate?.type==='CallExpression') {
      const [,start,end]=site.gate.arguments;
      if (!(frame.time>=start?.value && frame.time<end?.value)) continue;
    }
    const owners=nodes?.filter(site.matches)??[null];
    for (const owner of owners) {
      const layerId=owner?.id??site.id??info.layerId;
      if (!layerId) continue;
      const valueType=info.valueType??inferValueType(property,stops[0].v);
      const label=owner?.label??info.layerLabel??layerId;
      const shared=!!seq.shared || owners.length>1;
      const clock=sequenceClock(seq,sourceIndex(files),entry);
      const keyframes=stops.map((k,i)=>({
        id:k.id,time:k.t,rawValue:typeof k.v==='string'?k.v:JSON.stringify(k.v),
        numericValue:typeof k.v==='number'?k.v:null,vec2Value:Array.isArray(k.v)?k.v:null,valueType,
        inInterp:seq.step?'hold':k.inInterp??'linear',outInterp:seq.step?'hold':k.outInterp??'linear',
        inEase:k.inEase,outEase:k.outEase,continuous:!!k.continuous,autoBezier:!!k.autoBezier,muted:!!k.muted,
        sourceRef:{file:mod.file,start:node.elements[i].start,end:node.elements[i].end,jsKeyIndex:i}
      }));
      const track={
        id:info.trackId??createHash('sha256').update([info.permanentId??layerId,layerId,property].join(':')).digest('hex'),
        objectPermanentId:owner?.permanentId??info.permanentId,layerId,instanceId:layerId,layerLabel:label,
        propertyKey:property,displayName:label+' · '+property,mechanism:'jsKeyframes',valueType,shared,
        isRealKeyframeTrack:true,editable:!shared && !!clock,clock,keyframes,duration:Math.max(.001,stops.at(-1).t),
        additiveTransform:property.startsWith('transform') && (!!site.wrapper || seq.owned && seq.expression.arguments.length===2),
        sourceLocation:sourceLocation(mod.file,mod.text,node.start,node.end)
      };
      Object.defineProperty(track,'sequence',{value:seq});
      results.push(track);
    }
  }
  return results;
}

function jsValue(input,type) {
  if (input==null) return;
  if (type==='scalar') return String(input).trim() && Number.isFinite(+input) ? +input : null;
  if (type==='vec2') {
    const v=(Array.isArray(input) ? input : String(input).trim().split(/[\s,]+/)).map(Number);
    return v.length===2 && v.every(Number.isFinite) ? v : null;
  }
  if (type==='transform' && !transformList(input)) return null;
  return String(input);
}

function localSeconds(clock,time) {
  const m=clock?.local;
  return m ? (time-m.origin)*m.rate+m.offset : time;
}

function sequenceEdit(stops,payload,valueType,window) {
  const {propertyKey,normalizedKeyValues}=payload;
  const value=jsValue(payload.value,valueType);
  if (value===null) return deny('关键帧数值或变换列表无效');
  const keys=stops.map(key=>({...key}));
  if (normalizedKeyValues!=null) {
    if (propertyKey!=='d' || !Array.isArray(normalizedKeyValues) ||
        new Set(normalizedKeyValues.map(item=>item?.id)).size!==normalizedKeyValues.length)
      return deny('无效的路径归一化目标');
    for (const item of normalizedKeyValues) {
      const hit=keys.find(k=>k.id===item?.id);
      if (!hit || !Number.isFinite(item.t) || Math.abs(hit.t-item.t)>1e-6 || typeof item.v!=='string')
        return deny('路径归一化目标已变化');
      hit.v=item.v;
    }
  }
  return editSequence(keys,{...payload,value},{javascript:true,window});
}

const encode=value=>JSON.stringify(value).replaceAll('<','\\u003c').replaceAll('>','\\u003e');
const same=(a,b)=>JSON.stringify(a)===JSON.stringify(b);
function changes(seq,key,index) {
  const {mod,node,stops,timeField,valueField}=seq;
  const entry=node.elements[index], prior=stops[index];
  const fields=fieldMap(entry),edits=[],missing=[];
  for (const name of ['t','v','inInterp','outInterp','inEase','outEase','continuous','autoBezier','muted']) {
    const field=name==='t'?timeField:name==='v'?valueField:name;
    if (same(prior[name],key[name]) || key[name]===undefined) continue;
    const old=fields.get(field);
    if (old) edits.push(patch(mod,old.start,old.end,encode(key[name])));
    else missing.push(field+':'+encode(key[name]));
  }
  if (missing.length) {
    const pos=entry.properties.at(-1).end;
    edits.push(patch(mod,pos,pos,', '+missing.join(', ')));
  }
  return edits;
}

function inert(node) {
  if (!node) return false;
  if (node.type==='ArrayExpression') return node.elements.every(inert);
  const fields=fieldMap(node);
  if (fields) return node.properties.every(p=>!p.computed && inert(p.value));
  return literal(node)!==undefined;
}

// Prove the actual callee and data, never a name or a source annotation.
function privateSampler(mod,node) {
  if (node.callee?.type!=='Identifier' || ![2,3].includes(node.arguments?.length) ||
      node.arguments[0].type!=='ObjectExpression') return false;
  const binding=mod.lookup(node.callee);
  return !!binding && !binding.written && !binding.ambiguous && isSampler(mod,binding.init) && inert(node.arguments[0]);
}

function editSequenceSource(seq,items) {
  const {mod,node,stops,timeField,valueField}=seq;
  const edits=[];
  const prior=new Map(stops.map((k,i)=>[k.id,i]));
  if (!node.elements.every(inert) &&
      (items.length!==stops.length || items.some((k,i)=>prior.get(k.id)!==i)))
    return deny('停点包含作者表达式，不能改变其求值顺序或次数');
  for (const [i,entry] of node.elements.entries()) {
    const next=items.find(k=>k.id===stops[i].id);
    if (!next) continue;
    for (const [name,value] of fieldMap(entry)) if (!inert(value) && !same(stops[i][name],next[name]))
      return deny('需要保留此停点中原有的表达式');
  }
  const raw=key=>{
    const index=prior.get(key.id);
    if (index==null) {
      const {t,v,...props}=key;
      return encode({...props,[timeField]:t,[valueField]:v});
    }
    const entry=node.elements[index];
    let text=slice(mod,entry);
    for (const edit of changes(seq,key,index).sort((a,b)=>b.start-a.start))
      text=text.slice(0,edit.start-entry.start)+edit.after+text.slice(edit.end-entry.start);
    return text;
  };
  if (!items.length) return removeSequence(seq);
  // Preserve the source between records, including comments, holes in
  // formatting and trailing commas. A moved record retains its own text.
  for (const [i,entry] of node.elements.entries()) {
    const key=items[i];
    if (!key) {
      // Remove just the preceding separator and this entry. There is
      // always a preceding stop here since an empty list is handled above.
      const start=node.elements[i-1].end, gap=mod.text.slice(start,entry.start);
      const comma=/^(?:\s|\/\*[\s\S]*?\*\/|\/\/[^\n]*\n)*,/.exec(gap);
      if (!comma) return deny('无法保留关键帧列表的分隔符');
      const at=start+comma[0].length-1;
      edits.push(patch(mod,at,at+1,''),patch(mod,entry.start,entry.end,''));
    } else if (prior.get(key.id)===i) edits.push(...changes(seq,key,i));
    else edits.push(patch(mod,entry.start,entry.end,raw(key)));
  }
  if (items.length>stops.length) {
    const at=node.elements.at(-1).end;
    edits.push(patch(mod,at,at,', '+items.slice(stops.length).map(raw).join(', ')));
  }
  return {ok:true,edits,keyframeCount:items.length};
}

function removeSequence(seq) {
  const {consumer:mod,site,expression:call,fn}=seq;
  if (!seq.owned) return deny('最后一帧属于作者的采样逻辑，无法确认无停点时的原有行为');
  if (call.arguments.length>(site.wrapper?2:3) || !inert(call.arguments[0]))
    return deny('删除采样会丢失作者添加的参数或表达式');
  const edits=[];
  if (site.wrapper) {
    if (!unwrapAnimation(mod,site.wrapper,call,seq.property,edits)) return deny('无法单独还原该动画的输入');
  } else if (site.prefix) {
    // Preserve all author bytes, including template substitutions after the
    // single separating space introduced with the additive transform.
    edits.push(patch(mod,site.before,site.after+1,''));
  } else {
    const fallback=call.arguments[2];
    let {before,after}=site, restored='';
    if (fallback) {
      // Acorn excludes the outer parentheses and comments from the
      // expression span. Keep the original bytes inside the added pair.
      const tail=mod.text.slice(call.arguments[1].end,call.end-1);
      const arg=tail.match(/^\s*,\s*([\s\S]*?)\s*$/)?.[1];
      if (arg?.startsWith('(') && arg.endsWith(')')) restored='${'+arg.slice(1,-1)+'}';
      else if (typeof fallback.value==='string' && arg===encode(fallback.value) && !fallback.value.includes('${'))
        restored=fallback.value;
      else return deny('原属性表达式已被手工改写，无法无损还原');
    } else {
      const prefix=' '+site.property+'="';
      if (mod.text.slice(before-prefix.length,before)!==prefix || mod.text[after]!=='"')
        return deny('新增的属性已被手工修改，无法还原');
      before-=prefix.length;
      after++;
    }
    edits.push(patch(mod,before,after,restored));
  }
  const uses=mod.lookup(fn.id)?.uses;
  if (slice(mod,fn).replace(/^function [\w$]+/,'function sampleMotion')===samplerText &&
      uses?.length===1 && uses[0]===call.callee && mod.parents.get(fn)===mod.ast &&
      ![...mod.exports.values()].some(ref=>ref.node?.name===fn.id.name)) {
    edits.push(patch(mod,fn.start,fn.end+(mod.text[fn.end]==='\n'?1:0),''));
  }
  return {ok:true,edits,keyframeCount:0};
}


function sampler(mod,at,edits) {
  // Reuse a renamed declaration if that exact binding reaches this site.
  for (const fn of mod.ast.body)
    if (samplerDigest(mod,fn)===samplerVersion && mod.lookup(at,fn.id.name)?.init===fn) return fn.id.name;
  // Avoid any author binding, including a nearer shadow at the target.
  for (let i=0;i<100;i++) {
    const name='sampleMotion'+(i||'');
    const fn=mod.lookup(at,name)?.init;
    if (samplerDigest(mod,fn)===samplerVersion) return name;
    if (!new RegExp('\\b'+name+'\\b').test(mod.text)) {
      const start=mod.text.startsWith('#!') ? mod.text.indexOf('\n')+1 : 0;
      edits.push(patch(mod,start,start,samplerText.replace('function sampleMotion','function '+name)+'\n'));
      return name;
    }
  }
}

function addSequence({files,entry,payload,preview,valueType,tracks}) {
  const {evidence,layerId,permanentId,propertyKey:property,sourceHint}=payload;
  let binding=evidence?.binding;
  if (!binding) {
    if (evidence?.node || payload.frame) return deny('缺少可验证的实例来源');
    const found=preview?.span ? {ok:true,span:preview.span} : resolveElementSpan(files,layerId,sourceHint);
    if (!found.ok) return found;
    const {file,openStart:start,openEnd:end,tag}=found.span;
    binding={file,start,end,tag,kind:'tag'};
  }
  const index=sourceIndex(files);
  const mod=index.moduleFor(binding.file);
  if (!mod) return deny('找不到独立的 JS 模块');
  const edits=[];
  const site=binding.kind==='tag' ? binding : evidence?.hint;
  const style=site && readAttrSpan(files[site.file],site.start,site.end,'style');
  const inline=inlineDeclarations(style).get(property);
  const transform=property.startsWith('transform');
  if (transform && cssTransformActive(evidence,style?.raw)) return deny('CSS 正在控制变换，脚本模板追加的 SVG 变换属性不会生效');
  if (inline?.duplicate) return deny('内联属性在同一元素上重复声明');
  const at=syntaxAt(mod.ast,binding.start).at(-1);
  if (!at) return deny('无法确认属性的词法作用域');
  const clock=clockAt(index,entry,mod,at);
  const existing=inline??readAttrSpan(mod.text,binding.start,binding.end,property);
  const direct=binding.kind==='tag' && !binding.window && (!transform || property==='transform' && !inline &&
    (!existing || existing.raw.trim() && existing.raw.trim()!=='none')) &&
    at.type==='TemplateElement' && clock;
  const adjusted=direct && clock.local ? {...payload,time:localSeconds(clock,payload.time)} : payload;
  const sequence=sequenceEdit([],adjusted,valueType,binding.window);
  if (!sequence.ok) return sequence;
  const spec={property,valueType,keys:sequence.items};
  if (!payload.frame) {
    spec.layerId=layerId;
    if (permanentId) spec.permanentId=permanentId;
  }
  if (preview) {
    if (!direct && (!binding.canAnimate || !binding.kind)) return deny('无法确认该属性的入口时钟');
  }
  const name=sampler(mod,at,edits);
  if (!name) return deny('无法隔离采样函数名称');
  const call=(time,base)=>name+'('+encode(spec)+', '+time+(base!==undefined?', '+base:'')+')';
  if (direct) {
    if (existing && transform) {
      edits.push(patch(mod,existing.start,existing.start,'${'+call(clock.name)+'} '));
    } else if (existing) {
      let fallback=encode(existing.raw);
      if (existing.raw.includes('${')) {
        const expr=extractTemplateExpr(existing.raw,0);
        if (!existing.raw.startsWith('${') || expr?.innerEnd!==existing.raw.length-1)
          return deny('复合属性需要在独立调用结果上添加动画');
        fallback='('+existing.raw.slice(2,-1)+')';
      }
      edits.push(patch(mod,existing.start,existing.end,'${'+call(clock.name,fallback)+'}'));
    } else {
      const insert=binding.end-(mod.text[binding.end-2]==='/'?2:1);
      edits.push(patch(mod,insert,insert,' '+property+'="${'+call(clock.name)+'}"'));
    }
    return {ok:true,edits,keyframeCount:1};
  }
  if (!binding.canAnimate) return deny('无法证明模板时钟');
  if (inline) {
    if (style.raw.includes('${') || /[&\\]/.test(style.raw) || binding.attributes?.style!==style.raw ||
        tracks.some(t=>t.layerId===layerId && t.sequence?.site.wrapper && t.sequence.site.property==='style'))
      return deny('无法独立保留该实例动态内联样式的其他声明');
    binding={...binding,inline:{before:style.raw.slice(0,inline.start-style.start),after:style.raw.slice(inline.end-style.start)}};
  }
  return composeAnimation({files,entry,binding,property,call,edits});
}

function planJSAnimation({files,entry,payload,preview,valueType}) {
  const tracks=preview?.tracks??payload.frame?.animations?.rawTracks??jsTracks(files,payload.frame,entry);
  const {layerId,propertyKey,sourceLocation:loc,evidence}=payload;
  const selected=tracks.filter(t=>t.mechanism==='jsKeyframes' && t.layerId===layerId && t.propertyKey===propertyKey);
  if (selected.length>1 && !loc) return deny('当前属性有多个数据来源，请指定轨道');
  if (selected.length) {
    const matches=loc ? selected.filter(t=>t.sourceLocation.file===loc.file && t.sourceLocation.start===loc.start &&
      t.sourceLocation.end===loc.end) : selected;
    if (matches.length!==1) return deny('轨道范围已变化，请重新选择');
    const [active]=matches, seq=active.sequence;
    if (!seq || active.shared) return deny('该关键帧数据有其他使用者，未确认独立范围');
    if (!active.editable || !active.clock) return deny('无法证明此序列的局部时钟');
    if (payload.action==='setEase' && !seq.curves) return deny('此求值函数不读取曲线手柄');
    const picked=payload.keyframeId || payload.keyframeIds?.length || payload.keyframeIndex!=null;
    if (active.clock.fixed) {
      if (!['update','upsert'].includes(payload.action??'upsert') || !picked && payload.time!==seq.stops[0].t)
        return deny('当前表达式只读取一个固定值');
      payload={...payload,time:seq.stops[0].t};
    } else if (!picked && ['upsert','create'].includes(payload.action??'upsert')) {
      const time=localSeconds(active.clock,payload.time);
      payload={...payload,time:active.clock.period?time%active.clock.period:time};
    }
    if (payload.frame && (!evidence?.binding || !seq.site.wrapper && evidence.binding.kind!=='tag'))
      return deny('无法证明当前轨道仅属于选中实例');
    // An executable guard owns the time domain. Descriptive fields on an
    // author's sequence cannot hide the effect or grant editing permission.
    const gate=seq.site.gate;
    const window=gate?.type==='CallExpression' ?
      {start:gate.arguments[1]?.value,end:gate.arguments[2]?.value} : undefined;
    const requested=evidence?.binding?.window;
    if (requested && (!window || window.start<requested.start || window.end>requested.end))
      return deny('该效果的求值时间超出本次局部范围');
    const updated=sequenceEdit(seq.stops,payload,active.valueType,window);
    if (!updated.ok) return updated;
    if (active.clock.period && updated.items.some(k=>k.t>active.clock.period)) return deny('停点超出局部时钟周期');
    return editSequenceSource(seq,updated.items);
  }
  if (loc || payload.keyframeId || payload.keyframeIds?.length || payload.keyframeIndex!=null)
    return deny('所选轨道已经离开当前实例');
  return addSequence({files,entry,payload,preview,valueType,tracks});
}

module.exports={jsTracks,planJSAnimation,transformList,bindings,privateSampler,localSeconds};
