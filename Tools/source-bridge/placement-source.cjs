'use strict';

// Source projection is rebuilt from the accepted files. Coordinates in this
// module are UTF-16 patch locations, never permanent identities or track IDs.
const {sourceIndex,callable,fieldName}=require('./runtime/engine/source-graph.cjs');
const path=require('node:path').posix;
const {parseMarkup}=require('./runtime/engine/source-syntax.cjs');
const {dependencyPath}=require('./runtime/engine/discovery.cjs');
const {createHash}=require('node:crypto');
const hash=value=>createHash('sha256').update(value).digest('hex');
const cache=new WeakMap();
const numeric=n=>Number.isFinite(n?.value) ? n.value :
  n?.type==='UnaryExpression' && ['-','+'].includes(n.operator) && Number.isFinite(n.argument.value)
    ? (n.operator==='-'?-1:1)*n.argument.value : undefined;
const is=(mod,node,binding)=>!!binding && node?.type==='Identifier' && mod.lookup(node)===binding;
const unaryMethod=(node,key)=>node?.type==='CallExpression' && !node.optional && node.arguments.length===1 &&
  node.callee.type==='MemberExpression' && !node.callee.optional && fieldName(node.callee)===key;
const span=(mod,node)=>{
  const prefix=mod.text.slice(0,node.start);
  return {file:mod.file,start:node.start,end:node.end,line:prefix.split('\n').length,column:node.start-prefix.lastIndexOf('\n')};
};

function record(node) {
  if (node?.type!=='ObjectExpression') return;
  const fields=new Map();
  for (const p of node.properties) {
    const key=fieldName(p);
    if (p.type!=='Property' || p.computed || p.kind!=='init' || p.method || p.shorthand ||
        typeof key!=='string' || key==='__proto__' || fields.has(key) ||
        !(numeric(p.value)!=null || p.value.type==='Literal' && !p.value.regex && !p.value.bigint)) return;
    fields.set(key,p.value);
  }
  return fields;
}

function result(fn) {
  if (!callable(fn) || fn.generator || fn.async || !fn.params.every(p=>p.type==='Identifier')) return;
  if (fn.body.type!=='BlockStatement') return fn.body;
  const stmts=fn.body.body;
  if (stmts.at(-1)?.type!=='ReturnStatement' || stmts.slice(0,-1).some(s=>
      s.type!=='VariableDeclaration' && s.type!=='FunctionDeclaration' && !s.directive)) return;
  return stmts.at(-1).argument;
}

// Accept a straight-line string builder only when the accumulated value is
// read once by the final return. A loop, an intermediate read or a branch
// could consume an append more than once or make its lifetime conditional.
function renderFlow(mod,fn) {
  const value=result(fn);
  if (value) return {value};
  if (!callable(fn) || fn.async || fn.generator || fn.body.type!=='BlockStatement' ||
      !fn.params.every(p=>p.type==='Identifier')) return;
  const lines=fn.body.body, final=lines.at(-1);
  if (final?.type!=='ReturnStatement' || !final.argument) return;
  let output;
  const writes=new Set(), parts=[];
  for (const line of lines.slice(0,-1)) {
    if (line.type==='VariableDeclaration' || line.type==='FunctionDeclaration' || line.directive) continue;
    const op=line.expression;
    if (line.type!=='ExpressionStatement' || op.operator!=='+=' || op.left.type!=='Identifier') return;
    const target=mod.lookup(op.left);
    if (target?.kind!=='let' || target.ambiguous || output && output!==target) return;
    if (!output) {
      if (target.id.start<=fn.body.start || target.id.end>=op.start ||
          typeof target.init?.value!=='string' && target.init?.type!=='TemplateLiteral') return;
      output=target;
      parts.push(target.init);
    }
    writes.add(op.left);
    parts.push(op.right);
  }
  if (!output) return;
  const reads=output.uses.filter(use=>!writes.has(use));
  if (reads.length!==1 || reads[0].start<final.argument.start) return;
  return {value:final.argument,output,parts};
}

// Mark only proposed graphic calls in a throwaway XML skeleton. Parsing the
// returned string distinguishes a child of the artwork from a substitution
// inside an attribute, a comment, a definition or an unused expression.
function graphicSites(mod,flow,sites) {
  const accepted=new Set(), positions=new Map();
  if (!sites.size) return accepted;
  let text='', cost=0;
  const pending=[flow.value];
  while (pending.length) {
    if (++cost>50000 || text.length>8*1024*1024) return accepted;
    const n=pending.pop();
    if (typeof n==='string') text+=n;
    else if (!n) return accepted;
    else if (sites.has(n)) { positions.set(text.length,n);text+='<g/>'; }
    else if (n.type==='Literal' && typeof n.value==='string') text+=n.value;
    else if (n.type==='TemplateLiteral') {
      for (let i=n.expressions.length;i>=0;i--) {
        pending.push(n.quasis[i].value.cooked);
        if (i) pending.push(n.expressions[i-1]);
      }
    } else if (n.type==='BinaryExpression' && n.operator==='+') pending.push(n.right,n.left);
    else if (n.type==='Identifier') {
      const b=mod.lookup(n);
      if (flow.output && b===flow.output) pending.push(...flow.parts.toReversed());
      else if (b?.kind==='const' && !exposed(b) && b.init?.end<n.start) pending.push(b.init);
      else text+=' ';
    } else text+=' ';
  }
  let invalid=false;
  const tree=parseMarkup('frame.svg',text,()=>{invalid=true});
  if (invalid || tree.childNodes.length!==1 || tree.childNodes[0].tagName!=='svg') return accepted;
  const nodes=[tree.childNodes[0]];
  while (nodes.length) {
    const n=nodes.pop();
    if (n.tagName!=='svg' && n.tagName!=='g') continue;
    const site=positions.get(n.sourceCodeLocation.startOffset);
    if (site) accepted.add(site);
    else for (const child of n.childNodes) nodes.push(child);
  }
  return accepted;
}

function exposed(binding) {
  return !binding || binding.ambiguous || binding.written || binding.uses.length!==1 ||
    [...binding.mod.exports.values()].some(e=>e.node?.type==='Identifier' && binding.mod.lookup(e.node)===binding);
}

// No callback execution to guess whether a branch can be duplicated. Admit
// pure expression trees and inspect the callees, including captured bindings.
function pureFunction(mod,fn,index,locals=new Set(),active=new Set()) {
  const value=result(fn);
  if (!value || active.has(fn) || active.size>48) return false;
  const args=new Set([...locals,...fn.params.map(p=>mod.lookup(p))]);
  const check=n=>pure(mod,n,index,args,new Set(active).add(fn));
  // Include even unused initializers. Merely checking the return value would
  // duplicate hidden side effects during a split.
  if (fn.body.type==='BlockStatement' && !fn.body.body.slice(0,-1).every(s=>s.directive ||
      s.type==='FunctionDeclaration' || s.kind==='const' && s.declarations.every(d=>d.id.type==='Identifier' && check(d.init))))
    return false;
  return check(value);
}

function pure(mod,node,index,locals=new Set(),active=new Set()) {
  if (!node || active.has(node) || active.size>48) return false;
  const check=n=>pure(mod,n,index,locals,new Set(active).add(node));
  switch (node.type) {
    case 'Literal': return !node.regex && !node.bigint;
    case 'Identifier': {
      const binding=mod.lookup(node);
      return !!binding && !binding.written && !binding.ambiguous &&
        (locals.has(binding) || binding.kind==='const' && check(binding.init));
    }
    case 'TemplateLiteral': return node.expressions.every(check);
    case 'LogicalExpression': case 'BinaryExpression': return check(node.left) && check(node.right);
    case 'ConditionalExpression': return check(node.test) && check(node.consequent) && check(node.alternate);
    case 'UnaryExpression': return node.operator!=='delete' && check(node.argument);
    case 'MemberExpression': return node.object.type==='Identifier' && locals.has(mod.lookup(node.object)) && fieldName(node)!=null;
    case 'CallExpression': {
      if (node.optional) return false;
      const callee=node.callee;
      if (require('./js-animation.cjs').privateSampler(mod,node)) return node.arguments.slice(1).every(check);
      if (callee.type==='MemberExpression' && !callee.optional) {
        const key=fieldName(callee), owner=callee.object;
        if (key==='join' && node.arguments.length===1 && typeof node.arguments[0].value==='string') {
          const array=owner.callee;
          if (owner.type!=='CallExpression' || owner.optional || array.type!=='MemberExpression' || array.optional) return false;
          let fn;
          if (fieldName(array)==='from' && array.object.name==='Array' && !mod.lookup(array.object) && owner.arguments.length===2) {
            const shape=owner.arguments[0], length=shape.properties?.[0];
            if (shape.type!=='ObjectExpression' || shape.properties.length!==1 || fieldName(length)!=='length' ||
                length.computed || length.kind!=='init' || !check(length.value)) return false;
            fn=owner.arguments[1];
          } else if (fieldName(array)==='map' && array.object.type==='ArrayExpression' &&
              array.object.elements.every(check) && owner.arguments.length===1) fn=owner.arguments[0];
          return !!fn && pureFunction(mod,fn,index,locals,new Set(active).add(node));
        }
      }
      if (!node.arguments.every(check)) return false;
      if (callee.type==='MemberExpression' && callee.object.name==='Math' && !mod.lookup(callee.object))
        return /^(abs|pow|sign|min|max|round|floor|ceil|trunc|sin|cos|tan|sqrt|hypot|exp|log)$/.test(fieldName(callee));
      const fn=index.resolve(mod,callee);
      return !!fn && pureFunction(fn.mod,fn.node,index,callee===fn.node?locals:new Set(),new Set(active).add(node));
    }
    default:return false;
  }
}

function scalar(mod,node,member,fields) {
  const value=numeric(node);
  if (value!=null) return {node,value};
  if (node?.type==='MemberExpression' && is(mod,node.object,member)) {
    const key=fieldName(node), n=fields.get(key);
    if (numeric(n)!=null) return {node:n,key,value:numeric(n),read:node};
  }
  if (node?.operator==='??' && node.left.type==='MemberExpression' && is(mod,node.left.object,member) &&
      fieldName(node.left)!=null)
    {
      const key=fieldName(node.left), value=scalar(mod,fields.has(key)?node.left:node.right,member,fields);
      return value && {...value,fallback:key};
    }
}

function bounds(mod,test,time,member,fields,allowStrict=false) {
  if (test.type!=='LogicalExpression' || test.operator!=='&&') return;
  const domain={};
  for (const op of [test.left,test.right]) {
    if (op.type!=='BinaryExpression') return;
    const lhs=is(mod,op.left,time);
    if (!lhs && !is(mod,op.right,time)) return;
    const strict=allowStrict && op.operator===(lhs?'>':'<');
    const key=strict || op.operator===(lhs?'>=':'<=')?'start':op.operator===(lhs?'<':'>')?'end':null;
    const bound=scalar(mod,lhs?op.right:op.left,member,fields);
    if (!key || !bound || domain[key] || (member && !bound.key)) return;
    domain[key]=strict ? {...bound,strict:true,value:require('./validation-plan.cjs').adjacentTime(bound.value,true)} : bound;
  }
  return domain.start.value<domain.end.value ? domain : undefined;
}

// Keep parent, source origin, speed and source offset separate even when
// several representations give the same affine function.
function formula(mod,node,time,member,fields) {
  if (is(mod,node,time)) return {origin:0,rate:1,offset:0,base:node,unitNode:node};
  if (node.type!=='BinaryExpression') return;
  const scalarAt=n=>scalar(mod,n,member,fields);
  const right=scalarAt(node.right), side=right??scalarAt(node.left);
  if (!side) return;
  const part=formula(mod,right?node.left:node.right,time,member,fields);
  if (!part || part.period!=null) return;
  const value=side.value;
  if (node.operator==='%' && right && value>0) {
    part.period=value;
  } else if (node.operator==='*' || node.operator==='/' && right && value!==0) {
    const multiple=node.operator==='*'?value:1/value;
    if (part.offset===0 && !part.rateRef && node.operator==='*') part.rateRef=side;
    else delete part.rateRef;
    part.rate*=multiple;
    part.offset*=multiple;
    delete part.offsetRef;
  } else if (node.operator==='-' && right && !part.originRef && part.rate===1 && part.offset===0) {
    part.origin=value;
    part.originRef=side;
    part.unitNode=node;
  } else if (node.operator==='+' || node.operator==='-') {
    if (!right && node.operator==='-') {
      part.rate*=-1;
      part.offset*=-1;
      delete part.rateRef;
    }
    const sign=right && node.operator==='-'?-1:1;
    part.offsetRef=part.offset===0 && !part.offsetRef?{...side,sign}:null;
    part.offset+=sign*value;
  } else return;
  if ([part.rate,part.offset].every(Number.isFinite)) return part;
}

// A private, time-dependent initializer can be evaluated on the clip clock
// only if the entire chain moves together. Never remove a declaration that
// supplies another consumer or move a binding across a lexical scope.
function privateClockInputs(mod,body,time) {
  const within=(n,scope)=>scope.start<=n.start && n.end<=scope.end;
  const driven=new Map(), moving=new Set();
  function reads(n) {
    if (!n?.type) return false;
    if (n.type==='Identifier') {
      const binding=mod.lookup(n);
      if (!binding?.uses.includes(n)) return false;
      if (binding===time) return true;
      if (binding.kind!=='const' || !binding.init || within(binding.init,body)) return false;
      if (!driven.has(binding)) {
        driven.set(binding,false);
        driven.set(binding,reads(binding.init));
      }
      if (driven.get(binding)) moving.add(binding);
      return driven.get(binding);
    }
    let depends=false;
    // Visit every sibling, even after finding a direct time read.
    for (const v of Object.values(n)) {
      if (Array.isArray(v)) { for (const c of v) if (reads(c)) depends=true; }
      else if (v?.type && reads(v)) depends=true;
    }
    return depends;
  }
  reads(body);
  if (!moving.size) return [];
  const fn=mod.parents.get(time.id), block=fn?.body;
  if (block?.type!=='BlockStatement') return;
  const statements=[];
  for (const binding of moving) {
    const statement=mod.parents.get(mod.parents.get(binding.id));
    if (binding.written || binding.ambiguous || statement?.declarations?.length!==1 ||
        mod.parents.get(statement)!==block || statement.end>body.start) return;
    statements.push(statement);
  }
  const allowed=[body,...statements];
  if ([...moving].some(b=>b.uses.some(n=>!allowed.some(scope=>within(n,scope))))) return;
  return statements.sort((a,b)=>a.start-b.start);
}

function driver(mod,body,time,member,fields,canMoveInputs=false) {
  const refs=time.uses.filter(n=>n.start>=body.start && n.end<=body.end);
  // A free variable initialized outside the consumer still reads the original
  // clock. Changing just the gate (or the direct reads) would desync the pose.
  const inputs=privateClockInputs(mod,body,time);
  if (!inputs || inputs.length && !canMoveInputs)
    return {kind:'unknown',reason:'片段还读取在外部求值的时间参数，无法只改变当前实例的取时'};
  if (inputs.length) return {kind:'affine',origin:0,rate:1,offset:0,sharedTime:true,inputs};
  if (!refs.length) return {kind:'static',origin:0,rate:0,offset:0};
  // In markup, t*3 might be a position, not a 3x clock. Give the whole
  // template one clock, including any subsequently created adjustment.
  const leaf=body.tag || body.type==='TemplateLiteral' &&
    /^\s*<(circle|ellipse|line|rect|path|polygon|polyline|image|text|use)\b/.test(body.quasis[0].value.cooked);
  if (!member && (refs.length>1 || canMoveInputs && leaf))
    return {kind:'affine',origin:0,rate:1,offset:0,sharedTime:true};
  if (refs.length!==1) return {kind:'unknown'};
  let node=refs[0], parsed=formula(mod,node,time,member,fields);
  while (node!==body) {
    const parent=mod.parents.get(node);
    if (!parent) break;
    const next=formula(mod,parent,time,member,fields);
    if (!next) break;
    node=parent;
    parsed=next;
  }
  return {...parsed,node,kind:parsed.period?'remainder':'affine'};
}

function parentClock(mod,node,time) {
  if (node.operator==='/' && node.left.type==='CallExpression' &&
      node.left.callee.type==='MemberExpression' && node.left.callee.object.name==='Math' &&
      !mod.lookup(node.left.callee.object) && fieldName(node.left.callee)==='floor' && node.left.arguments.length===1) {
    const fps=numeric(node.right), product=node.left.arguments[0];
    if (!(fps>0) || product.operator!=='*') return;
    const raw=numeric(product.right)===fps ? product.left : numeric(product.left)===fps ? product.right : null;
    const clock=raw && formula(mod,raw,time);
    if (clock) return {...clock,fps};
    return;
  }
  return formula(mod,node,time);
}

function boundary(parent,value) {
  if (parent.fps) {
    const scaled=value*parent.fps;
    if (!Number.isSafeInteger(Math.floor(scaled))) return NaN;
    const frame=Math.floor(scaled);
    value=(frame/parent.fps>=value?frame:frame+1)/parent.fps;
  }
  return (value-parent.offset)/parent.rate;
}

function describe(placement,i) {
  const {mod,anchor,body,sourceMod,domain,parent,clock,type,reason}=placement;
  const raw=mod.text.slice(body.start,body.end);
  const label=/\bid\s*=\s*["']([\w:.-]+)["']/.exec(raw)?.[1] ?? body.callee?.name ??
    /<([\w:-]+)/.exec(raw)?.[1] ?? '片段';
  const {kind,origin,rate,offset,period}=clock;
  return {originIndex:i,label,type,source:span(sourceMod,anchor),consumer:span(mod,body),
    start:boundary(parent,domain.start.value),end:boundary(parent,domain.end.value),
    clock:{kind,origin,rate,offset,period,parentRate:parent.rate,parentOffset:parent.offset,parentFPS:parent.fps},reason};
}

// Blank the substitutions without changing UTF-16 offsets. Only an entire
// drawable element inside the returned SVG can be gated. An attribute, a
// definition and an arbitrary substring of source text are not placements.
function inlineElements(mod,template) {
  if (!template.quasis[0].value.cooked?.trimStart().startsWith('<svg') ||
      template.quasis.some(q=>q.value.raw!==q.value.cooked)) return [];
  const base=template.start+1;
  const text=template.quasis.map((q,i)=>q.value.raw+(i===template.expressions.length?'':
    ' '.repeat(template.quasis[i+1].start-q.end))).join('');
  let invalid=false;
  const tree=parseMarkup('fragment.svg',text,()=>{invalid=true});
  if (invalid || tree.childNodes.length!==1 || tree.childNodes[0].tagName!=='svg') return [];
  const elements=[];
  function collect(element) {
    if (element.tagName==='svg' || element.tagName==='g') return element.childNodes.forEach(collect);
    if (!/^(circle|ellipse|line|rect|path|polygon|polyline|image|text|use)$/.test(element.tagName) ||
        element.childNodes.length) return;
    const loc=element.sourceCodeLocation;
    const start=base+loc.startOffset, end=base+loc.endOffset;
    const expressions=template.expressions.filter(e=>e.start>start && e.end<end);
    if (!expressions.length) return;
    elements.push({type:'TemplateLiteral',start,end,expressions,tag:element.tagName});
  }
  collect(tree.childNodes[0]);
  return elements;
}

function returnsGraphic(node) {
  let left=node;
  while (left?.type==='BinaryExpression' && left.operator==='+') left=left.left;
  const first=left?.type==='TemplateLiteral'?left.quasis[0].value.cooked:left?.value;
  return typeof first==='string' && /^\s*<(g|circle|path|line|polygon|polyline|ellipse|rect|image|text|use)\b/.test(first);
}

// Only a dense, immutable literal or Array.from with a literal length has
// an ordinal that denotes the same member at every seek. A filtered index,
// sampled count or the order of DOM nodes is never an identity.
function fixedGenerator(mod,call,index,time) {
  const callee=call?.callee;
  if (call?.type!=='CallExpression' || call.optional || callee.type!=='MemberExpression' || callee.optional) return;
  let callback,count;
  if (fieldName(callee)==='from' && callee.object.name==='Array' && !mod.lookup(callee.object) && call.arguments.length===2) {
    const fields=record(call.arguments[0]);
    if (fields?.size!==1) return;
    count=numeric(fields.get('length'));
    callback=call.arguments[1];
  } else if (unaryMethod(call,'map')) {
    let array=callee.object;
    if (array.type==='Identifier') {
      const b=mod.lookup(array);
      if (b?.kind!=='const' || exposed(b)) return;
      array=b.init;
    }
    if (array?.type!=='ArrayExpression' || !array.elements.every(n=>record(n) || n?.type==='Literal' && !n.regex && !n.bigint)) return;
    count=array.elements.length;
    callback=call.arguments[0];
  }
  if (!Number.isSafeInteger(count) || count<1 || count>4096 || !result(callback) ||
      callback.params.length!==2 || (callback.body.body?.length??1)!==1) return;
  const [value,ordinal]=callback.params.map(p=>mod.lookup(p));
  if (!value || !ordinal || ordinal.written || ordinal.ambiguous) return;
  const selected=new Map();
  let fallback=result(callback);
  // A member may have one explicit guard, or several guards after a split.
  // Keep a single shared fallback for all untouched calls.
  while (fallback.type==='ConditionalExpression' && fallback.test.operator==='===' && is(mod,fallback.test.left,ordinal)) {
    const i=numeric(fallback.test.right);
    if (!Number.isSafeInteger(i) || i<0 || i>=count || selected.has(i)) return;
    const terms=[], stack=[fallback.consequent];
    while (stack.length) {
      const part=stack.pop();
      if (part.operator==='+' && part.type==='BinaryExpression') {
        stack.push(part.right,part.left);
        continue;
      }
      if (part.type!=='ConditionalExpression' || part.alternate.value!=='') return;
      const domain=bounds(mod,part.test,time);
      if (!domain) return;
      terms.push({type:'guard',domain,anchor:part,body:part.consequent});
    }
    selected.set(i,terms);
    fallback=fallback.alternate;
  }
  if (!returnsGraphic(fallback) && !(fallback.type==='CallExpression' &&
      returnsGraphic(result(index.resolve(mod,fallback.callee)?.node)))) return;
  return {ordinal,value,count,selected,fallback};
}

// In Three a retained object can sit on either side of its visible window.
// Only a direct, unconditional assignment inside the consumed seek function
// can provide that window. It never implies ownership of an animation clock.
function spatialPlacements(files) {
  const {threeEvidence,seekFunction}=require('./runtime/engine/three.cjs');
  const graph=threeEvidence(files);
  const items=[];
  for (const module of graph?.modules??[]) {
    const {mod}=module;
    if (module.base || !module.consumers.length || !mod.text.includes('visible')) continue;
    for (const site of module.declarations.values()) {
      if (!site.site.independent || !/^(?:Mesh|Group|Object3D|Points|Line|Sprite)$/.test(site.site.kind)) continue;
      const props=site.binding.uses.map(ref=>mod.parents.get(ref)).filter(n=>
        n.type==='MemberExpression' && (fieldName(n)==='visible' || n.computed && fieldName(n)==null));
      if (props.length!==1 || fieldName(props[0])!=='visible') continue;
      const anchor=mod.parents.get(props[0]), statement=mod.parents.get(anchor);
      if (anchor.type!=='AssignmentExpression' || anchor.left!==props[0] || anchor.operator!=='=' ||
          statement.type!=='ExpressionStatement') continue;
      const seek=seekFunction(mod,anchor);
      if (!seek?.time || seek.time.written || mod.parents.get(statement)!==seek.fn.body ||
          !module.consumers.some(c=>c.call.start>statement.end && seekFunction(mod,c.call)?.fn===seek.fn)) continue;
      const domain=bounds(mod,anchor.right,seek.time);
      if (!domain || domain.start.value<0) continue;
      const parent={rate:1,offset:0}, clock={kind:'static',origin:0,rate:0,offset:0};
      const item={mod,sourceMod:mod,anchor,body:site.node,domain,parent,clock,type:'three',site};
      item.projection={...describe(item,items.length),label:site.site.name,threeSource:site.key};
      items.push(item);
    }
  }
  return items;
}

function discover(files,entry,duration,sceneTable) {
  const cached=cache.get(files);
  if (cached?.entry===entry && cached?.duration===duration && cached?.sceneTable===sceneTable) return cached.items;
  const items=[], index=sourceIndex(files);
  const main=index.exported(entry,'frameSVG');
  const time=main?.node.params?.[0];
  const length=duration??numeric(index.exported(entry,'duration')?.node);
  if (sceneTable && time) {
    const scenes=require('./scene-placements.cjs').discoverScenes(files,entry,length,sceneTable,{bounds,driver,describe});
    if (scenes.length) {
      cache.set(files,{entry,duration,sceneTable,items:scenes});
      return scenes;
    }
  }
  const flow=time && renderFlow(main.mod,main.node);
  if (!flow) {
    const spatial=/\.html?$/i.test(entry) ? spatialPlacements(files) : [];
    cache.set(files,{entry,duration,sceneTable,items:spatial});
    return spatial;
  }
  let cost=0;

  function visit(node,context,depth=0) {
    if (!node || depth>40 || ++cost>20000 || context.visited.has(node)) return;
    context.visited.add(node);
    const {mod,time,parent,argumentsByName,issue}=context;
    const next=(n,ctx=context)=>visit(n,ctx,depth+1);
    function implicit(body,extra={}) {
      if (!context.root || issue || !Number.isFinite(length) || length<=0) return;
      add({type:'implicit',anchor:body,body,domain:{start:{value:0},end:{value:length}},...extra});
    }
    if (node.type==='TemplateLiteral') {
      if (context.root && returnsGraphic(node) && !node.expressions.some(e=>e.type==='ConditionalExpression' &&
          e.alternate.value==='')) { implicit(node);return; }
      const leaves=context.root?inlineElements(mod,node):[];
      for (const part of [...node.expressions,...leaves].sort((a,b)=>a.start-b.start)) {
        if (part.tag) implicit(part,{inline:true});
        else if (!leaves.some(e=>part.start>e.start && part.end<e.end)) next(part);
      }
      return;
    }
    // A concatenation is a sibling list. Its parser nesting must not consume
    // the recursion budget intended for nested factories and compositions.
    if (node.type==='BinaryExpression' && node.operator==='+') {
      const siblings=[node.right,node.left];
      while (siblings.length && cost<=20000) {
        const term=siblings.pop();
        if (term.type==='BinaryExpression' && term.operator==='+') {
          cost++;
          siblings.push(term.right,term.left);
        } else next(term);
      }
      return;
    }
    if (node.type==='Identifier') {
      const b=mod.lookup(node);
      if (context.root && flow.output && b===flow.output) {
        for (const part of flow.parts) next(part);
        return;
      }
      if (b?.kind==='const' && !b.written && !b.ambiguous && !argumentsByName.has(b))
        next(b.init,{...context,issue:issue || (exposed(b)?'返回值存在其他消费者':undefined)});
      return;
    }
    function add(info) {
      const {body,member,fields,domain}=info;
      const clock=driver(mod,body,time,member,fields,context.root && !member && !info.generator);
      const locals=new Set([time,member,info.generator?.ordinal,info.generator?.value].filter(Boolean));
      const reason=issue || (context.shared && !info.localTable ? '该来源由多个父实例共同调用' : undefined) || info.issue || clock.reason ||
        (!pure(mod,body,index,locals)?'无法证明分支及工厂无外部写入、随机或重复求值':undefined);
      if (info.type==='implicit' && reason) return;
      const item={mod,sourceMod:mod,time,parent,consumption:node,...info,clock,reason};
      const projection=describe(item,items.length);
      if (info.generator) projection.label+=' · '+(info.serial+1);
      if (!Number.isFinite(projection.start) || !Number.isFinite(projection.end) || projection.start>=projection.end) return;
      items.push({...item,projection});
    }
    if (node.type==='ConditionalExpression' && node.alternate.value==='') {
      const domain=bounds(mod,node.test,time);
      if (domain) add({type:'guard',anchor:node,domain,body:node.consequent});
      return;
    }
    if (node.type!=='CallExpression' || node.optional) return;
    if (unaryMethod(node,'join') && node.arguments[0].value==='') {
      const map=node.callee.object;
      const generator=context.root && fixedGenerator(mod,map,index,time);
      if (generator) {
        for (let serial=0;serial<generator.count;serial++) {
          const terms=generator.selected.get(serial);
          if (terms) for (const term of terms) add({...term,generator,serial});
          else implicit(generator.fallback,{generator,serial});
        }
        return;
      }
      if (!unaryMethod(map,'map')) return;
      const filter=map.callee.object;
      if (!unaryMethod(filter,'filter')) return;
      const callback=map.arguments[0], check=filter.arguments[0];
      const body=result(callback), test=result(check);
      if (!body || !test || !callback.params[0] || !check.params[0]) return;
      const member=mod.lookup(callback.params[0]), predicate=mod.lookup(check.params[0]);
      let array=filter.callee.object, sourceMod=mod, alias, localTable=false;
      if (array.type==='Identifier') {
        const b=mod.lookup(array);
        if (b?.written || b?.ambiguous) return;
        if (exposed(b)) alias='集合还有其他读取、索引或导出';
        const arg=argumentsByName.get(b);
        if (arg) { array=arg.node;sourceMod=arg.mod;localTable=true; }
        if (array.type==='Identifier') {
          const def=sourceMod.lookup(array);
          if (def?.written || def?.kind!=='const') return;
          if (exposed(def)) alias='集合还有其他读取、索引或导出';
          array=def.init;
        }
      }
      if (array?.type!=='ArrayExpression' || !array.elements.every(row=>record(row))) return;
      for (const row of array.elements) {
        const fields=record(row),domain=bounds(mod,test,time,predicate,fields);
        if (!domain) continue;
        add({type:'row',anchor:row,array,sourceMod,domain,member,fields,body,localTable,
          issue:alias || (callback.params.length!==1 || check.params.length!==1 ||
            (check.body.body?.length??1)>1 || (callback.body.body?.length??1)>1 ?
            '回调依赖成员序号、集合或额外求值':undefined)});
      }
      return;
    }
    const fn=index.resolve(mod,node.callee);
    const value=result(fn?.node);
    if (!value) return;
    if (context.root && returnsGraphic(value) && !value.expressions?.some(e=>e.type==='ConditionalExpression' && e.alternate.value==='')) {
      implicit(node);
      return;
    }
    const args=new Map();
    let child;
    for (const [i,param] of fn.node.params.entries()) {
      const argument=node.arguments[i];
      if (!argument) return;
      const binding=fn.mod.lookup(param);
      args.set(binding,{mod,node:argument});
      const map=parentClock(mod,argument,time);
      if (map && !map.period && map.rate>0 && !parent.fps) {
        if (child) return;
        child={time:binding,parent:{rate:map.rate*parent.rate,offset:(parent.offset-map.origin)*map.rate+map.offset,fps:map.fps}};
      }
    }
    if (!child || context.path.has(fn.node)) return;
    const callee=node.callee.type==='Identifier' && mod.lookup(node.callee);
    const direct=callee && !callee.from && !callee.ambiguous && !callee.written &&
      callee.uses.every(n=>mod.parents.get(n)?.callee===n) &&
      ![...mod.exports.values()].some(e=>e.node?.type==='Identifier' && mod.lookup(e.node)===callee);
    next(value,{...child,mod:fn.mod,argumentsByName:args,visited:new Set(),path:new Set(context.path).add(fn.node),
      shared:context.shared || callee?.uses.length>1,issue:issue || (!direct?'子合成可能被其他入口消费':undefined)});
  }

  const clock=main.mod.lookup(time);
  if (clock && !clock.written) visit(flow.value,{mod:main.mod,time:clock,root:true,parent:{rate:1,offset:0},
    argumentsByName:new Map(),visited:new Set(),path:new Set([main.node])});
  const counts=new Map();
  for (const {anchor} of items) counts.set(anchor,(counts.get(anchor)??0)+1);
  const proposed=new Set(items.filter(p=>p.type==='implicit' && !p.inline).map(p=>p.consumption));
  const graphics=graphicSites(main.mod,flow,proposed);
  const unique=items.filter(item=>(item.generator || counts.get(item.anchor)===1) &&
    (item.type!=='implicit' || item.inline || graphics.has(item.consumption)));
  unique.forEach((item,i)=>{item.projection.originIndex=i;});
  cache.set(files,{entry,duration,sceneTable,items:unique});
  return unique;
}

// Read-only timeline evidence. A placement requires a reversible edit. A
// display interval needs only invariant output between proven boundaries.
// With arbitrary code, comparisons are extra seek points, never permission
// to fill the space between observations.
function projectionTiming(files,entry,origins=[]) {
  const source=files[entry];
  const inert=text=>!/<(?:[\w.-]+:)?(?:script|iframe|object|embed)\b|\son\w+\s*=|javascript\s*:/i.test(text);
  if (/\.(html?|svg)$/i.test(entry))
    return {constantBetween:inert(source),boundaries:[]};
  const graph=sourceIndex(files), main=graph.exported(entry,'frameSVG');
  if (!main || !callable(main.node)) return {constantBetween:false,boundaries:[]};
  const {mod,node:fn}=main, param=fn.params[0];
  const time=param?.type==='Identifier' && mod.lookup(param);
  const boundaries=new Set(), strings=new Set(), offsets=new Set();
  function test(n) {
    if (n.type==='LogicalExpression' && ['&&','||'].includes(n.operator)) return test(n.left) && test(n.right);
    if (n.type==='UnaryExpression' && n.operator==='!') return test(n.argument);
    if (n.type!=='BinaryExpression') return false;
    const left=is(mod,n.left,time);
    if (!(left?['>=','<']:['<=','>']).includes(n.operator) || !(left || is(mod,n.right,time))) return false;
    const v=numeric(left?n.right:n.left);
    if (!Number.isFinite(v)) return false;
    if (v>0) boundaries.add(v);
    return true;
  }
  function fixed(n) {
    if (!n) return false;
    if (n.type==='Literal') return typeof n.value==='string' && inert(n.value);
    if (n.type==='Identifier') return strings.has(mod.lookup(n));
    if (n.type==='TemplateLiteral') return n.quasis.every(q=>inert(q.value.cooked)) && n.expressions.every(fixed);
    if (n.type==='BinaryExpression' && n.operator==='+') return fixed(n.left) && fixed(n.right);
    return n.type==='ConditionalExpression' && test(n.test) && fixed(n.consequent) && fixed(n.alternate);
  }
  function statement(n) {
    if (n.type==='ReturnStatement') return fixed(n.argument);
    if (n.type==='BlockStatement') return n.body.every(statement);
    if (n.type==='IfStatement') return test(n.test) && statement(n.consequent) && (!n.alternate || statement(n.alternate));
    if (n.type==='VariableDeclaration' && n.kind!=='var') return n.declarations.every(d=>{
      const key=d.id.type==='Identifier' && mod.lookup(d.id);
      if (!key || key===time || key.ambiguous || !fixed(d.init)) return false;
      strings.add(key);
      return true;
    });
    const e=n.expression;
    return n.type==='ExpressionStatement' && e.type==='AssignmentExpression' &&
      ['+=','='].includes(e.operator) && e.left.type==='Identifier' && strings.has(mod.lookup(e.left)) && fixed(e.right);
  }
  // An import or setup call can arrange for additional DOM mutations
  // outside frameSVG. In that case use observations, even for a fixed return.
  function passive(n) {
    if (!n || callable(n)) return true;
    if (n.type==='ArrayExpression') return n.elements.every(passive);
    if (n.type==='ObjectExpression') return !!record(n);
    return pure(mod,n,graph);
  }
  const closed=mod.file===entry && mod.ast.body.every(item=>{
    const n=item.type==='ExportNamedDeclaration' ? item.declaration : item;
    return n?.type==='FunctionDeclaration' || n?.type==='VariableDeclaration' &&
      n.declarations.every(d=>d.id.type==='Identifier' && passive(d.init));
  });
  const body=fn.body;
  const exact=closed && !fn.async && !fn.generator && (fn.params.length===0 || fn.params.length===1 && time && !time.written) &&
    (body.type==='BlockStatement'?body.body.at(-1)?.type==='ReturnStatement' && statement(body):fixed(body));
  if (!exact) {
    const modules=new Set([mod.file]);
    for (const origin of origins) if (origin.tag && /\.m?js$/i.test(origin.file)) modules.add(origin.file);
    for (const file of modules) {
      const module=graph.moduleFor(file);
      if (!module) continue;
      function literalOrInit(node) {
        if (node.type!=='Identifier') return node;
        const b=module.lookup(node);
        return b?.kind==='const' && !b.ambiguous && !b.written && b.init || node;
      }
      for (const nodes of module.at.values()) for (const n of nodes) {
        if (n.type!=='BinaryExpression' || !['<','>','>=','<=','===','!=='].includes(n.operator)) continue;
        for (const operand of [n.left,n.right]) {
          const expr=literalOrInit(operand), value=numeric(expr);
          if (Number.isFinite(value) && value>0 && boundaries.size<4096) boundaries.add(value);
          // e.g. edge = event.end - blend. Which event reaches this
          // comparison is unknown. Verify candidate offsets in WebKit.
          if (module===mod && n.start>=fn.start && n.end<=fn.end &&
              expr.type==='BinaryExpression' && ['+','-'].includes(expr.operator) &&
              expr.left.type==='MemberExpression' && offsets.size<32) {
            const amount=numeric(literalOrInit(expr.right));
            if (Number.isFinite(amount) && amount!==0) offsets.add(expr.operator==='-'?-amount:amount);
          }
        }
      }
    }
  }
  return {constantBetween:!!exact,boundaries:[...boundaries].sort((a,b)=>a-b),
    ...(offsets.size?{offsets:[...offsets].sort((a,b)=>a-b)}:{})};
}

// Only the isolated provenance copy gets markers. Each literal row goes into
// a WeakMap at construction and the actual callback result is marked once.
// Neither a filtered index nor presence at one sampled time identifies a row.
function placementTrace(files,entry,attribute,duration,sceneTable) {
  const items=entry?discover(files,entry,duration,sceneTable):[];
  const origins=[], projections=[], hooks=new Map();
  const seenBodies=new Set();
  const map='globalThis['+JSON.stringify(attribute+'-rows')+']';
  function wrap(file,node,open,close) {
    if (!hooks.has(file)) hooks.set(file,[]);
    hooks.get(file).push({at:node.start,text:open,priority:-1},{at:node.end,text:close,priority:1});
  }
  for (const item of items) {
    const {mod,sourceMod,anchor,body,member,projection}=item;
    projections.push(projection);
    const index=projection.originIndex;
    // A guard may start with the very number a move will replace. Its
    // comparison operator survives the replacement and anchors the ledger.
    const start=item.type==='guard' ? anchor.test.left.left.end : anchor.start;
    const unique=[sourceMod.file,'placement',anchor.start,mod.file,body.start];
    if (item.generator) unique.push(item.serial);
    origins.push({index,kind:'placement',...projection.source,start,...item.ledgerPosition,
      placementMember:item.serial,stableKey:hash(JSON.stringify(unique))});
    if (item.type==='three') continue;
    if (item.inline) {
      if (!hooks.has(mod.file)) hooks.set(mod.file,[]);
      hooks.get(mod.file).push({at:body.start+1+body.tag.length,text:' '+attribute+'-placement="'+index+'"'});
      continue;
    }
    let id=index;
    if (item.generator && item.type==='implicit' && !seenBodies.has(body)) {
      const slots=Array(item.generator.count).fill(null);
      for (const sibling of items)
        if (sibling.body===body) slots[sibling.serial]=sibling.projection.originIndex;
      id=JSON.stringify(slots)+'['+item.generator.ordinal.id.name+']';
    }
    if (member) {
      wrap(sourceMod.file,anchor,'((row)=>(('+map+'??=new WeakMap()).set(row,'+index+'),row))(',')');
      id=map+'.get('+member.id.name+')';
    }
    if (!seenBodies.has(body)) {
      const attr=JSON.stringify(' '+attribute+'='), addition=JSON.stringify(' '+attribute+'-placement="');
      wrap(mod.file,body,"((text,id)=>typeof text==='string' && id!=null?text.replaceAll("+attr+','+addition+
        "+id+'\"'+"+attr+"):text)(",','+id+')');
      seenBodies.add(body);
    }
  }
  return {origins,projections,hooks};
}

// Reconstruct the surrounding returned markup without evaluating author JS.
// Parsing an isolated fragment would turn inert comments, templates, quoted
// attributes and non-HTML <audio> elements into standalone sound tracks.
function mediaContext(index,entry,consumer,markup) {
  const main=index.exported(entry,'frameSVG');
  let text='', start, count=0;
  const stack=main ? [[main.mod,result(main.node)]] : [];
  while (stack.length) {
    if (++count>40000 || text.length>8*1024*1024) return;
    const [mod,n]=stack.pop();
    if (typeof n==='string') { text+=n; continue; }
    if (!n) continue;
    if (n===consumer) {
      if (start!=null) return;
      start=text.length;
      text+=markup;
    } else if (n.type==='Literal' && typeof n.value==='string') text+=n.value;
    else if (n.type==='TemplateLiteral') {
      for (let i=n.expressions.length;i>=0;i--) {
        stack.push([mod,n.quasis[i].value.cooked]);
        if (i) stack.push([mod,n.expressions[i-1]]);
      }
    } else if (n.type==='BinaryExpression' && n.operator==='+') stack.push([mod,n.right],[mod,n.left]);
    else if (n.type==='Identifier') {
      const binding=mod.lookup(n);
      if (binding?.kind==='const' && !binding.written && !binding.ambiguous) stack.push([mod,binding.init]);
    } else if (n.type==='CallExpression') {
      const fn=index.resolve(mod,n.callee), value=result(fn?.node);
      if (value) stack.push([fn.mod,value]);
    }
  }
  if (start==null) return;
  return {doc:parseMarkup('view.html',text,()=>{}),start,end:start+markup.length};
}

// Identify an actually consumed media fragment, not all sound files on disk.
// No projection for arbitrary handlers, a computed path, a second time driver
// or a clock that cannot be represented as one continuous source interval.
function mediaPlacements(files,entry) {
  if (!/\.m?js$/i.test(entry) || !Object.values(files).some(text=>/<(?:audio|video)\b/i.test(text))) return [];
  const clips=[], index=sourceIndex(files);
  for (const p of discover(files,entry)) {
    const {body,clock,parent,reason,projection:{start,end}}=p;
    if (reason || parent.fps || clock.kind!=='affine' || body.type!=='TemplateLiteral' || body.expressions.length!==1 ||
        body.expressions[0]!==clock.node || !/#t=$/.test(body.quasis[0].value.cooked)) continue;
    const markup=body.quasis[0].value.cooked+'SOURCE_TIME'+body.quasis[1].value.cooked;
    const context=mediaContext(index,entry,p.consumption,markup);
    if (!context) continue;
    let track;
    function visit(n) {
      const pos=n.sourceCodeLocation?.startOffset;
      if ((n.tagName==='audio'||n.tagName==='video') && n.namespaceURI==='http://www.w3.org/1999/xhtml' &&
          pos>=context.start && pos<context.end) {
        const a=Object.fromEntries(n.attrs.map(attr=>[attr.name,attr.value]));
        if (!a.src?.endsWith('#t=SOURCE_TIME') || !a.src.includes('.') ||
            /^(?:[a-z]+:|\/)|[\\?]/i.test(a.src) || Object.keys(a).some(k=>k.startsWith('on')&&k!=='onloadedmetadata')) return;
        const gain=a.onloadedmetadata?.trim().match(/^this\.volume\s*=\s*([0-9.eE+-]+)\s*;?$/);
        if (a.onloadedmetadata && !gain) return;
        const volume=a.muted!=null?0:gain ? Number(gain[1]) : 1;
        const offset=(start*parent.rate+parent.offset-clock.origin)*clock.rate+clock.offset;
        const rate=parent.rate*clock.rate;
        let file;
        try { file=path.normalize(decodeURIComponent(a.src.split('#')[0])); }
        catch { return; }
        if (!dependencyPath(file) || ![rate,offset,volume].every(Number.isFinite) || volume<0 || volume>1) return;
        track={file,kind:n.tagName,start,end,offset,rate,volume};
      }
      for (const c of n.childNodes??[]) visit(c);
    }
    visit(context.doc);
    if (track) clips.push(track);
  }
  return clips;
}

module.exports={formula,discover,placementTrace,boundary,pureFunction,pure,result,mediaPlacements,projectionTiming};
