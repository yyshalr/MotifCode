'use strict';

// Navigation cues are evidence only when the user requests that specific
// time domain. They cannot narrow or widen an independently bound instance.
function timeScope(cues=[],target,time) {
  const invalid=reason=>({kind:'unbound',reason});
  if (target===undefined) {
    if (cues.length) return invalid('请指定完整实例或局部时间范围');
    return {kind:'instance'};
  }
  if (target?.kind==='instance' && target.start==null && target.end==null && target.id==null)
    return {kind:'instance'};
  let interval=target;
  if (target?.kind==='cue') {
    const matches=cues.filter(c=>(target.id==null || c.id===target.id) && c.start<=time && time<c.end);
    if (matches.length!==1 || cues.filter(c=>c.id===matches[0].id).length!==1)
      return invalid('当前没有唯一匹配的作者区间，请明确指定入出点');
    interval=matches[0];
  } else if (target?.kind!=='window') return invalid('未知的时间范围');
  const {start,end}=interval;
  if (!Number.isFinite(start) || !Number.isFinite(end) || start<0 || !(start<=time && time<end))
    return invalid('当前时刻不在指定的半开区间内');
  return {kind:'window',window:{start,end}};
}

const acorn=require('./runtime/node_modules/acorn');
const {walkScript,sourceIndex,fieldName,callable}=require('./runtime/engine/source-graph.cjs');
const {jsScripts}=require('./runtime/engine/dom-bindings.cjs');
const {parse:parseCSS}=require('./runtime/node_modules/postcss');
const {appendToScene,appendChild,syntaxAt,findOpeningTagEnd,resolveElementSpan,readOpeningTagAttributes,extractTemplateExpr}=require('./layer-ops.cjs');
const {htmlProperties}=require('./html-ops.cjs');
const {htmlTarget,cssKey}=require('./html-animation.cjs');
function expressionAt(mod,site) {
  return mod?.at.get(site.start)?.find(n=>n.end===site.end && ['Identifier','MemberExpression','CallExpression'].includes(n.type));
}

function fixedReturn(fn) {
  if (!callable(fn) || fn.async || fn.generator) return;
  if (fn.expression) return fn.body;
  if (fn.body.body.at(-1)?.type!=='ReturnStatement') return;
  let returns=0;
  walkScript(fn.body,n=>{
    if (callable(n)) return false;
    if (n.type==='ReturnStatement') returns++;
  });
  if (returns===1) return fn.body.body.at(-1).argument;
}

// Recover a fixed list of leaves from actual return expressions. An optional
// member, variable-length array or unproved string hole invalidates the list.
// Each leaf retains the expressions it passed through, so equal tags from
// different calls can be separated without using their observed DOM ordinal.
function literalLeaves(mod,node) {
  const raw=node.type==='Literal' ? node.value : node.type==='TemplateLiteral' ?
    node.quasis.map(q=>q.value.cooked).join('\x01') : null;
  if (typeof raw!=='string') return;
  const rows=[];
  let rest=raw;
  while (rest.trim()) {
    const m=/^\s*<([a-z][\w:-]*)(?:\s+[\w:.-]+\s*=\s*(?:"[^"<>]*"|'[^'<>]*'))*\s*\/>/i.exec(rest);
    if (!m) return;
    rows.push({file:mod.file,literal:node.start,tag:m[1],sites:[]});
    rest=rest.slice(m[0].length);
  }
  return rows;
}

function leaves(index,mod,node,stack=new Set()) {
  if (!node || stack.has(node) || stack.size>48) return;
  const nested=new Set(stack).add(node);
  if (node.type==='BinaryExpression' && node.operator==='+') {
    const a=leaves(index,mod,node.left,nested), b=leaves(index,mod,node.right,nested);
    return a && b && a.length+b.length<=512 ? a.concat(b) : undefined;
  }
  if (node.type==='Literal' || node.type==='TemplateLiteral') return literalLeaves(mod,node);
  let value;
  if (node.type==='CallExpression' && !node.optional) {
    if (node.callee.name==='__svgEdit') return leaves(index,mod,node.arguments[0],nested);
    const fn=index.resolve(mod,node.callee);
    if (fn) value={mod:fn.mod,node:fixedReturn(fn.node)};
  } else if (node.type==='Identifier' || node.type==='MemberExpression') value=index.resolve(mod,node);
  if (!value?.node) return;
  const list=leaves(index,value.mod,value.node,nested);
  if (list) for (const row of list) row.sites.push(mod.file+':'+node.start+':'+node.end);
  return list;
}

function compositeBinding(files,entry,renderer,{origin,calls},tag) {
  if (!origin || !renderer || !calls?.length || origin.inLoop || calls.some(c=>c.inLoop)) return;
  if (!calls.some(c=>c.kind==='container' || c.cached || c.indirect)) return;
  const index=sourceIndex(files);
  const mod=index.moduleFor(entry);
  for (let i=calls.length-1;i>=0;i--) {
    const site=calls[i];
    if (site.file!==entry || site.fnStart!==renderer.start || site.fnEnd!==renderer.end) continue;
    const use=expressionAt(mod,site);
    if (!use) continue;
    const list=leaves(index,mod,use);
    if (!list?.length) continue;
    const consumers=calls.slice(0,i+1).map(c=>c.file+':'+c.start+':'+c.end);
    const matches=list.filter(leaf=>leaf.file===origin.file && leaf.literal===origin.literalStart &&
      leaf.tag===tag && consumers.every(key=>leaf.sites.includes(key)));
    if (matches.length!==1) continue;
    const position=list.indexOf(matches[0]);
    return {file:site.file,start:site.start,end:site.end,kind:'instance',tag,
      ...(list.length>1 ? {iterationIndex:position,size:list.length,composite:true}:{}),
      canAnimate:!!renderer.params?.length};
  }
}

function exclusiveUse(binding,use) {
  // Mutually exclusive calls may consume the same producer at different
  // times. An inner expression belongs to one caller only if it has one use.
  return binding && !binding.ambiguous && !binding.written &&
    binding.uses.length===1 && binding.uses[0]===use;
}

const ownerOf=(fn,owner)=>fn && fn.mod.file===owner.file && fn.node.start===owner.fnStart && fn.node.end===owner.fnEnd;

// A dispatch table can choose a different function on each shot. Follow
// immutable object fields and spread imports to the actual observed callee.
// Guards read the function but must not invoke it a second time.
function tableConsumer(index,mod,callee,owner) {
  const binding=mod.lookup(callee);
  if (binding?.kind!=='const' || binding.written ||
      binding.uses.some(u=>u!==callee && mod.parents.get(u)?.operator!=='!')) return false;
  function contains(m,node,seen=new Set()) {
    if (!node || seen.has(node)) return false;
    const branch=new Set(seen).add(node);
    if (node.type==='LogicalExpression')
      return contains(m,node.left,branch) || contains(m,node.right,branch);
    if (node.type==='ConditionalExpression')
      return contains(m,node.consequent,branch) || contains(m,node.alternate,branch);
    if (node.type==='MemberExpression' && node.computed && fieldName(node)==null)
      return contains(m,node.object,branch);
    if (node.type==='ObjectExpression')
      return node.properties.some(p=>contains(m,p.type==='SpreadElement'?p.argument:p.value,branch));
    if (node.type==='Identifier') {
      const def=m.lookup(node);
      if (!def || def.written || def.ambiguous || def.uses.length!==1) return false;
      if (def.from) {
        const next=index.exported(def.from,def.imported);
        return next && contains(next.mod,next.node,branch);
      }
      return contains(m,def.init,branch);
    }
    return callable(node) && ownerOf({mod:m,node},owner);
  }
  return !!contains(mod,binding.init);
}

function oneArgumentUse(index,mod,call,inner) {
  const slot=call.arguments.findIndex(arg=>arg.start<=inner.start && inner.end<=arg.end);
  if (slot<0) return false;
  const fn=index.resolve(mod,call.callee);
  const param=fn?.node.params?.[slot];
  if (!param?.name) return false;
  const binding=fn.mod.lookup(param);
  const result=fixedReturn(fn.node);
  const uses=binding?.uses;
  if (!result || !uses?.length || binding.written) return false;
  // A reordered group evaluates its arguments before choosing a return arm.
  // Each arm may interpolate a supplied fragment at most once.
  const count=expr=>uses.filter(id=>expr.start<=id.start && id.end<=expr.end);
  if (result.type==='ConditionalExpression' && call.callee===fn.node) {
    const a=count(result.consequent), b=count(result.alternate);
    const guard=count(result.test);
    return a.length<=1 && b.length<=1 && a.length+b.length>0 &&
      a.length+b.length+guard.length===uses.length &&
      [...a,...b].every(id=>{
        const parent=fn.mod.parents.get(id);
        return parent?.type==='TemplateLiteral' || result.alternate===id || parent?.callee?.type==='ArrowFunctionExpression' &&
          parent.arguments?.includes(id) && oneArgumentUse(index,fn.mod,parent,id);
      }) &&
      guard.every(id=>fn.mod.parents.get(id)?.type==='LogicalExpression');
  }
  return uses.length===1 && count(result).length===1 &&
    (uses[0]===result || fn.mod.parents.get(uses[0])?.type==='TemplateLiteral');
}

// Follow a string after the proposed patch site. Writes to an object, tuple
// storage and a second read must be addressed at a proven outer read instead.
// A local string accumulator is safe only when its completed value exits once.
function readOncePerEvaluation(mod,source,use) {
  // A single lexical read may run once per loop iteration or per invocation
  // of a nested closure. Verify its execution context relative to the write.
  for (let n=mod.parents.get(use);n;n=mod.parents.get(n)) {
    if (n.type==='Program' || callable(n)) return n.start<=source.start && source.end<=n.end;
    if (/^(For|ForIn|ForOf|DoWhile|While)Statement$/.test(n.type) &&
        !(n.start<=source.start && source.end<=n.end)) return false;
  }
  return false;
}

// A single accumulator can leave a function bare or inside one optional
// group. Both exits must be in the same return and each must use it once.
function optionalGroup(index,mod,reads) {
  if (reads.length!==2) return false;
  return reads.some((bare,i)=>{
    const arm=mod.parents.get(bare), wrapped=reads[1-i], call=mod.parents.get(wrapped);
    if (arm?.type!=='ConditionalExpression' || mod.parents.get(arm)?.type!=='ReturnStatement' ||
        call?.type!=='CallExpression' || call.optional || call.arguments.some(a=>a.type==='SpreadElement') ||
        !(arm.consequent===bare && arm.alternate===call || arm.alternate===bare && arm.consequent===call) ||
        !oneArgumentUse(index,mod,call,wrapped)) return false;
    const {node:fn,mod:owner}=index.resolve(mod,call.callee);
    const value=fixedReturn(fn), arg=fn.params[call.arguments.indexOf(wrapped)];
    if (value?.type!=='TemplateLiteral' || !arg) return false;
    const n=value.expressions.indexOf(owner.lookup(arg).uses[0]);
    return n>=0 && /^<g(?:\s|>)/.test(value.quasis[0].value.cooked) &&
      value.quasis[n].value.cooked.endsWith('>') && value.quasis[n+1].value.cooked==='</g>' &&
      n===value.expressions.length-1;
  });
}

// Prove primitive strings without calling the author. In particular a
// similarly named method on a user object could duplicate its argument.
function stringResult(index,mod,node,args=new Map(),path=new Set()) {
  if (!node || path.has(node) || path.size>=48) return false;
  const seen=new Set(path).add(node);
  const string=n=>stringResult(index,mod,n,args,seen);
  switch (node.type) {
    case 'Literal': return typeof node.value==='string';
    case 'TemplateLiteral': return true;
    case 'BinaryExpression': return node.operator==='+' && (string(node.right) || string(node.left));
    case 'ConditionalExpression': return string(node.consequent) && string(node.alternate);
    case 'Identifier': {
      const binding=mod.lookup(node);
      if (!binding || binding.written || binding.ambiguous) return false;
      if (args.has(binding)) return args.get(binding)();
      const value=index.resolve(mod,node);
      return !!value && stringResult(index,value.mod,value.node,args,seen);
    }
    case 'CallExpression': {
      if (node.optional || node.arguments.some(a=>a.type==='SpreadElement')) return false;
      const callee=node.callee;
      if (callee.type==='MemberExpression' && !callee.optional && fieldName(callee)==='slice' && string(callee.object)) return true;
      const target=index.resolve(mod,callee), fn=target?.node;
      if (!callable(fn) || fn.async || fn.generator) return false;
      const inputs=new Map(args);
      fn.params.forEach((p,i)=>{
        if (p.type==='Identifier' && node.arguments[i]) inputs.set(target.mod.lookup(p),()=>string(node.arguments[i]));
      });
      const exits=[];
      if (fn.expression) exits.push(fn.body);
      else {
        if (!['ReturnStatement','ThrowStatement'].includes(fn.body.body.at(-1)?.type)) return false;
        walkScript(fn.body,n=>{
          if (callable(n)) return false;
          if (n.type==='ReturnStatement') exits.push(n.argument);
        });
      }
      return exits.length>0 && exits.every(n=>stringResult(index,target.mod,n,inputs,seen));
    }
    default: return false;
  }
}

function singleInsertion(index,mod,call,node) {
  const [pattern,fragment]=call.arguments, method=call.callee;
  return !call.optional && call.arguments.length===2 && fragment===node &&
    method.type==='MemberExpression' && !method.optional && fieldName(method)==='replace' &&
    pattern.type==='Literal' && typeof pattern.value==='string' && pattern.value.length>0 &&
    stringResult(index,mod,method.object) && stringResult(index,mod,fragment);
}

function singleConsumption(index,mod,node) {
  const seen=new Set();
  const append=expr=>expr?.callee?.type==='ArrowFunctionExpression' &&
    [appendToScene.toString(),appendChild.toString()].includes(mod.text.slice(expr.callee.start,expr.callee.end));
  while (node && !seen.has(node)) {
    seen.add(node);
    const parent=mod.parents.get(node);
    if (!parent) return false;
    if (parent.type==='ReturnStatement' || callable(parent) && parent.body===node) return true;
    if (parent.type==='VariableDeclarator' || parent.type==='AssignmentExpression') {
      const target=parent.id??parent.left;
      if (target.type!=='Identifier' || parent.type==='AssignmentExpression' && !['=','+='].includes(parent.operator))
        return false;
      const binding=mod.lookup(target);
      if (!binding || binding.ambiguous) return false;
      const reads=binding.uses.filter(id=>{
        const use=mod.parents.get(id);
        return use?.type!=='AssignmentExpression' || use.left!==id || !['=','+='].includes(use.operator);
      });
      if (reads.some(id=>!readOncePerEvaluation(mod,parent,id))) return false;
      if (reads.length>1 && reads.every(id=>{
        const call=mod.parents.get(id);
        return append(call) && call.arguments[1]===id && mod.parents.get(call)?.type==='ReturnStatement';
      })) return true;
      if (reads.length!==1) return optionalGroup(index,mod,reads);
      node=reads[0];
      continue;
    }
    if (parent.type==='CallExpression' && parent.callee!==node) {
      if (append(parent) || parent.callee.name==='__svgEdit' || parent.callee.params?.at(-1)?.name==='__svgEditInput' ||
          singleInsertion(index,mod,parent,node) || oneArgumentUse(index,mod,parent,node)) { node=parent; continue; }
      return false;
    }
    if (parent.type==='MemberExpression') {
      // A method may copy its receiver or select a different fragment. Only
      // joining the already-proven rows preserves their individual counts.
      const call=mod.parents.get(parent);
      if (parent.object!==node || fieldName(parent)!=='join' || call?.type!=='CallExpression' ||
          call.callee!==parent) return false;
      node=call;
      continue;
    }
    if (parent.type==='ArrayExpression') {
      const member=mod.parents.get(parent);
      if (fieldName(member??{})!=='join') return false;
    } else if (!['TemplateLiteral','ConditionalExpression','LogicalExpression','BinaryExpression',
      'ChainExpression','SequenceExpression','AwaitExpression'].includes(parent.type)) return false;
    node=parent;
  }
  return false;
}

function consumptionProven(files,binding,hint) {
  if (!binding || !/\.m?js$/i.test(binding.file)) return !!binding;
  const index=sourceIndex(files), mod=index.moduleFor(binding.file);
  if (!mod) return false;
  const {origin,calls=[]}=hint;
  let site=expressionAt(mod,binding);
  if (!site && origin?.file===mod.file) {
    site=mod.at.get(origin.literalStart)?.find(n=>n.type==='Literal' || n.type==='TemplateLiteral');
  }
  if (!site && binding.kind==='tag')
    site=syntaxAt(mod.ast,binding.start).findLast(n=>n.type==='Literal'||n.type==='TemplateLiteral');
  if (!site) return false;
  if (site.type==='CallExpression' && !binding.composite && !binding.byKey && binding.iterationIndex==null) {
    // A forwarding call may reuse one argument a different number of times
    // later. The currently returned tag count says nothing about that edge.
    for (const arg of site.arguments) {
      const value=index.resolve(mod,arg);
      const carries=[origin,...calls].some(c=>c && (
        c.file===mod.file && arg.start<=c.start && c.end<=arg.end ||
        value && c.file===value.mod.file && value.node.start<=c.start && c.end<=value.node.end));
      if (carries && !oneArgumentUse(index,mod,site,arg)) return false;
    }
  }
  return singleConsumption(index,mod,site);
}

// An edge is private only if every enclosing consumer is accounted for.
// This is independent of how many siblings happened to render this time.
function privateConsumer(files,entry,renderer,site,remaining) {
  const index=sourceIndex(files);
  let owner=site;
  const proof={};
  function root() {
    return owner.file===entry && renderer && owner.fnStart===renderer.start && owner.fnEnd===renderer.end;
  }
  for (const call of remaining) {
    if (root()) return false;
    if (call.inLoop || call.cached || call.reference) return false;
    const mod=index.moduleFor(call.file);
    const use=expressionAt(mod,call);
    if (use?.type!=='CallExpression' || !singleConsumption(index,mod,use)) return false;
    if (owner.file===call.file && owner.fnStart===call.fnStart && use.start<=owner.start && owner.end<=use.end) {
      if (!oneArgumentUse(index,mod,use,owner)) return false;
      owner=call;
      continue;
    }
    const producer=index.resolve(mod,use.callee);
    if (ownerOf(producer,owner)) {
      const sole=call.soleTarget;
      const verified=sole && sole.file===owner.file && sole.start===owner.fnStart && sole.end===owner.fnEnd;
      if (!verified) {
        if (owner.file!==call.file || use.callee.type!=='Identifier') return false;
        const local=mod.lookup(use.callee);
        if (!exclusiveUse(local,use.callee)) {
          // A private dynamic extent can isolate one explicit invocation
          // of a shared synchronous function. Branch exclusion alone cannot.
          if (call.file!==entry || call.fnStart!==renderer?.start || call.fnEnd!==renderer?.end ||
              !call.stableKey || producer.node.async || producer.node.generator || !local ||
              local.ambiguous || local.written || !local.uses.every(ref=>{
                const parent=mod.parents.get(ref);
                return parent?.type==='CallExpression' && parent.callee===ref && !parent.optional &&
                  ref.start>=renderer.body.start && ref.end<=renderer.body.end;
              })) return false;
          proof.invocation={file:entry,start:use.start,end:use.end,key:call.stableKey};
        }
      }
    } else if (use.callee.type!=='Identifier' || !tableConsumer(index,mod,use.callee,owner)) return false;
    owner=call;
  }
  return root() && proof;
}

// An empty result can indicate an absent object. Multiple nonempty returns
// require branch evidence and cannot establish a single source declaration.
function singleReturn(fn) {
  if (!fn || fn.async || fn.generator) return null;
  const results=[];
  function result(expr) {
    if (expr?.type==='ConditionalExpression') {
      result(expr.consequent);
      result(expr.alternate);
    } else if (expr?.value!=='' && !(expr?.type==='TemplateLiteral' &&
        !expr.expressions.length && !expr.quasis[0].value.cooked)) results.push(expr);
  }
  if (fn.expression) result(fn.body);
  else {
    if (fn.body.body.at(-1)?.type!=='ReturnStatement') return null;
    walkScript(fn.body,n=>{
      if (/Function(?:Declaration|Expression)$/.test(n.type)) return null;
      if (n.type==='ReturnStatement') result(n.argument);
    });
  }
  return results.length===1 ? results[0] : null;
}

// Definition-level inspection may read the returned root even before WebKit
// has supplied an instance. This establishes no authority to write that span.
function definitionOpening(files,definition) {
  const file=definition?.file, source=files[file];
  if (typeof source!=='string' || !/\.m?js$/i.test(file)) return;
  const ast=sourceIndex(files).moduleFor(file)?.ast;
  if (!ast) return;
  const fn=syntaxAt(ast,definition.start).find(n=>n.start===definition.start && n.end===definition.end &&
    /Function(?:Declaration|Expression)$/.test(n.type));
  const literal=singleReturn(fn);
  if (literal?.type!=='TemplateLiteral') return;
  const match=/^(\s*)<([\w:-]+)(?=[\s/>])/.exec(literal.quasis[0].value.raw);
  if (!match) return;
  const start=literal.start+1+match[1].length;
  const open=findOpeningTagEnd(source,start);
  if (open && open.openEnd<literal.end) return {kind:'tag',file,start,end:open.openEnd,tag:match[2]};
}

const properties = new Set(('x y x1 y1 x2 y2 r rx ry cx cy width height d points opacity transform fill stroke stroke-width stroke-opacity fill-opacity stroke-linecap stroke-linejoin stroke-dasharray stroke-dashoffset fill-rule filter mask clip-path font-size font-family font-style font-weight letter-spacing text-anchor visibility vector-effect stroke-miterlimit paint-order color').split(' '));
const geometryTargets = {
  d: ['path'], points: ['polyline','polygon'], r: ['circle'], rx: ['rect','ellipse'], ry: ['rect','ellipse'],
  cx: ['circle','ellipse'], cy: ['circle','ellipse'], x1: ['line'], y1: ['line'], x2: ['line'], y2: ['line'],
  x: ['rect','text','use','image','svg'], y: ['rect','text','use','image','svg'],
  width: ['rect','image','use','svg'], height: ['rect','image','use','svg']
};
function supportsAnimationProperty(key,tag,html=false) {
  if (html) return htmlProperties.has(key);
  if (/^transform\.(x|y|rotation|scale|translate)$/.test(key)) return true;
  return properties.has(key) && (!tag || !Object.hasOwn(geometryTargets,key) || geometryTargets[key].includes(tag));
}

function lineColAt(src, offset) {
  const clamped = Math.max(0, Math.min(src.length, offset));
  let line = 1;
  let lastNl = -1;
  for (let i = 0; i < clamped; i++) {
    if (src.charCodeAt(i) === 10) {
      line++;
      lastNl = i;
    }
  }
  return { line, col: clamped - lastNl };
}

function inferValueType(propertyKey, sampleValue) {
  const p = String(propertyKey || '').toLowerCase();
  if (p === 'd' || p === 'path') return 'path';
  if (p === 'fill' || p === 'stroke' || p === 'stop-color' || p === 'color' || p === 'background-color') return 'color';
  if (p === 'transform') return 'transform';
  if (p === 'translate' || p === 'transform.translate' || p === 'position' || p === 'scale') {
    if (typeof sampleValue === 'string' && /[\s,]/.test(sampleValue.trim())) return 'vec2';
  }
  if (typeof sampleValue === 'number' || (typeof sampleValue === 'string' && /^[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?$/i.test(sampleValue.trim()))) {
    return 'scalar';
  }
  if (typeof sampleValue === 'string' && (/^#[0-9a-f]{3,8}$/i.test(sampleValue.trim()) || /^rgba?\(/i.test(sampleValue.trim()))) {
    return 'color';
  }
  if (typeof sampleValue === 'string' && /^\s*M\s*-?\d/i.test(sampleValue)) {
    return 'path';
  }
  return 'discrete';
}

function jsMemberName(member) {
  if (member?.type !== 'MemberExpression') return undefined;
  return member.computed ? member.property.value : member.property.name;
}

function literalKeyframeValue(node) {
  if (node?.type === 'Literal' && ['string', 'number'].includes(typeof node.value)) return node.value;
  if (node?.type === 'UnaryExpression' && node.operator === '-' && typeof node.argument.value === 'number') {
    return -node.argument.value;
  }
  return undefined;
}

function sourceLocation(file, src, start, end) {
  const { line, col: column } = lineColAt(src, start);
  return { file, start, end, line, column };
}

function locationKey(loc) {
  return loc ? JSON.stringify([loc.file, loc.start, loc.end]) : null;
}

function generatorLocation(files, span, definition, graph, acorn) {
  if (!span) return null;
  const { file, openStart, closeEnd } = span;
  const src = files[file];
  for (const { ast, baseOffset } of jsScripts(file, src, acorn)) {
    const from = openStart - baseOffset;
    const to = closeEnd - baseOffset;
    let owner = null;
    let template = null;
    let withinLoop = false;
    const isLoop = n => /^(?:For(?:Of|In)?|While|DoWhile)Statement$/.test(n.type);
    const isMap = n => n.type === 'CallExpression' &&
      (['map', 'flatMap'].includes(jsMemberName(n.callee)) || (jsMemberName(n.callee) === 'from' && n.callee.object.name === 'Array'));
    const isFunction = n => /Function(?:Declaration|Expression)$/.test(n.type);
    walkScript(ast, node => {
      if (node.start > from || node.end < from) return false;
      if (isFunction(node)) owner = node;
      if (node.type === 'TemplateLiteral') template = node;
      if (isLoop(node) || isMap(node)) withinLoop = true;
    });
    if (withinLoop) {
      if (owner) return sourceLocation(file, src, baseOffset + owner.start, baseOffset + owner.end);
      const enclosing = graph?.dynamicGenerators?.[file]?.find(g => g.start <= openStart && g.end >= closeEnd);
      if (enclosing) return enclosing;
    }
    if (!owner || !template) continue;
    const dependencies = new Set();
    let generated = false;
    for (const expr of template.expressions) {
      if (expr.start < from || expr.end > to) continue;
      walkScript(expr, node => {
        if (node.type === 'Identifier') dependencies.add(node.name);
        if (isMap(node)) generated = true;
      });
    }
    // A collection can be assembled in a loop before its containing markup is returned.
    const collectWrites = (node, writes) => walkScript(node, part => {
      if (part !== node && isFunction(part)) return false;
      let target;
      if (part.type === 'CallExpression' && part.callee.type === 'MemberExpression') target = part.callee.object;
      if (part.type === 'AssignmentExpression') target = part.left;
      if (part.type === 'VariableDeclarator') target = part.id;
      while (target?.type === 'MemberExpression') target = target.object;
      if (target?.type === 'Identifier') writes.add(target.name);
    });
    walkScript(owner, node => {
      if (generated || (node !== owner && isFunction(node))) return false;
      if (node.start >= from) return false;
      if (isLoop(node)) {
        const writes = new Set();
        collectWrites(node, writes);
        generated = [...writes].some(name => dependencies.has(name));
      } else if (node.type === 'VariableDeclarator' || node.type === 'AssignmentExpression') {
        const target = node.id ?? node.left;
        if (target.type === 'Identifier' && dependencies.has(target.name)) {
          walkScript(node.init ?? node.right, part => { if (isMap(part)) generated = true; });
        }
      }
    });
    if (generated) return locationKey(definition) === locationKey({ file, start: baseOffset + owner.start, end: baseOffset + owner.end })
      ? definition : sourceLocation(file, src, baseOffset + owner.start, baseOffset + owner.end);
  }
  return null;
}

function inspectAttributeExpression(raw, acorn) {
  const matches = [];
  for (let i = 0; i < raw.length; i++) {
    if (raw[i] === '\\') { i++; continue; }
    if (!raw.startsWith('${', i)) continue;
    const expression = extractTemplateExpr(raw, i);
    if (!expression) return { mechanism: 'mixedOrOpaque' };
    matches.push(expression);
    i = expression.innerEnd;
  }
  if (!matches.length) return null;
  if (!acorn) return { mechanism: 'mixedOrOpaque' };
  if (matches.length>1) return {mechanism:'customFunction',template:true};
  const expression = matches[0];
  let node;
  try {
    // Wrapping in parentheses requires the entire interpolation to parse as one expression.
    node = acorn.parse('(' + expression.expr + '\n)', { ecmaVersion: 'latest' }).body[0].expression;
  } catch {
    return { mechanism: 'mixedOrOpaque' };
  }
  const name = node.type === 'CallExpression' ? node.callee.name : null;
  const builtins = new Set(['Math', 'Number', 'String', 'Boolean', 'parseFloat', 'parseInt']);
  if (name && !builtins.has(name)) return { mechanism: 'customFunction', expression, params: node.arguments, name };

  let hasNumericInput = node.type === 'Identifier';
  walkScript(node, part => {
    if ((part.type === 'Literal' && typeof part.value === 'number') ||
        (part.type === 'Identifier' && builtins.has(part.name)) ||
        (part.type === 'BinaryExpression' && ['+','-','*','/','%','**'].includes(part.operator))) hasNumericInput = true;
  });
  return { mechanism: hasNumericInput ? 'mathExpression' : 'mixedOrOpaque', expression };
}

// Mask complete interpolations without changing UTF-16 offsets. PostCSS locates
// the declaration, while its value and eventual replacement use the real text.
function inlineDeclarations(style) {
  const result = new Map();
  if (!style) return result;
  const {raw,start:base} = style;
  let masked = '', cursor = 0;
  while (cursor < raw.length) {
    const at = raw.indexOf('${',cursor);
    if (at < 0) break;
    const expression = extractTemplateExpr(raw,at);
    if (!expression) return result;
    masked += raw.slice(cursor,at) + 'x'.repeat(expression.innerEnd+1-at);
    cursor = expression.innerEnd+1;
  }
  try {
    const rule = parseCSS('x{'+masked+raw.slice(cursor)+'}').first;
    for (const decl of rule.nodes.filter(n=>n.type==='decl')) {
      const offset = decl.source.start.offset - 2 + decl.prop.length + decl.raws.between.length;
      const value = raw.slice(offset,offset+decl.value.length);
      const key = decl.prop.toLowerCase();
      result.set(key,{raw:value,start:base+offset,end:base+offset+value.length,duplicate:result.has(key)});
    }
  } catch {
    // An invalid inline declaration has no independently writable value.
  }
  return result;
}

function cssTransformActive(evidence,style) {
  const node = evidence?.node;
  if (node?.matchedStyles?.transform || node?.matchedStyles?.['-webkit-transform'] ||
      node?.runtimeAnimations?.some(effect=>effect.keyframes?.some(k=>k.properties?.transform != null))) return true;
  const raw = node?.svgAttrs?.style ?? evidence?.binding?.attributes?.style ?? style;
  if (!raw || !/transform/i.test(raw)) return false;
  const declarations = inlineDeclarations({raw,start:0});
  return declarations.has('transform') || declarations.has('-webkit-transform');
}

function validTemplate(value,quote,acorn) {
  if (!['"',"'"].includes(quote)) return false;
  try {
    const delimiter=String.fromCharCode(96);
    const text=delimiter+value+delimiter;
    const {body}=acorn.parse(text,{ecmaVersion:'latest',sourceType:'module'});
    const node=body[0]?.expression;
    return body.length===1 && node?.type==='TemplateLiteral' && node.end===text.length &&
      node.expressions.every(n=>n.type!=='SequenceExpression') &&
      node.quasis.every(q=>q.value.cooked!=null && !q.value.cooked.includes(quote) && !q.value.cooked.includes('<'));
  } catch { return false; }
}

function propertyEvidence({ files, entry, frame, evidence, layerId, permanentId, semanticRole, layerKind, dynamicCount, parentId,
  svgAttrs = {}, computedStyles = {}, mapping = null, model = null, graph = null, animResult }) {
  svgAttrs = {...svgAttrs,...evidence?.node?.svgAttrs};
  computedStyles = {...computedStyles,...evidence?.node?.computedStyles};
  const html = htmlTarget(evidence);
  const current = key => {
    if (html) return computedStyles[key] ?? staticStyles.get(key)?.raw;
    // A CSS matrix is the displayed base, never the value for an additive stop.
    if (key === 'transform' && computedStyles.transform && cssTransformActive(evidence,svgAttrs.style))
      return computedStyles.transform;
    // A computed CSS matrix or path(...) is not an SVG transform/d attribute.
    if (key === 'transform' || key === 'd' || key === 'points') return svgAttrs[key];
    const value = computedStyles[key] || svgAttrs[key];
    if (/^(?:x|y|cx|cy|rx|ry|r|width|height|stroke-width|stroke-dashoffset)$/.test(key) &&
        /^[-+]?(?:\d+(?:\.\d*)?|\.\d+)px$/.test(value)) return value.slice(0,-2);
    return value;
  };
  const tracksForLayer = (animResult.rawTracks || []).filter(t => t.layerId === layerId || (permanentId && t.objectPermanentId === permanentId));
  const objPerm = permanentId || layerId;
  const semantics = Object.hasOwn(graph?.objectSemantics ?? {}, layerId) ? graph.objectSemantics[layerId] : null;
  const definition = mapping?.definition ?? semantics?.definition ?? null;
  const callsite = mapping?.callsite ?? semantics?.callsite ?? null;
  const graphCallsite = locationKey(callsite) === locationKey(semantics?.callsite) ? semantics?.callsite : callsite;
  const defKey = locationKey(definition);
  const siteKey = locationKey(callsite);
  const relatedInstances = !defKey ? [] : Object.entries(graph?.objectSemantics ?? {})
    .filter(([, row]) => locationKey(row.definition) === defKey &&
      (row.callsite?.instanceSpec || locationKey(row.callsite) !== defKey)).map(([id]) => id);
  const shared = Boolean(definition && (mapping?.scopeKind === 'definition' || (callsite && definition.file !== callsite.file)
    || graph?.definitionUses?.[defKey]?.length > 1
    || (graphCallsite?.instanceSpec && relatedInstances.length > 1)));

  const readSite = evidence?.binding?.kind === 'tag' ? evidence.binding :
    evidence?.hint?.origin && !evidence.hint.origin.dom ? {...evidence.hint,tag:evidence.hint.origin.tag,kind:'tag'} :
      !frame && shared ? definitionOpening(files,definition) : null;
  const found = html ? {ok:!!readSite,span:readSite && {file:readSite.file,tag:readSite.tag,openStart:readSite.start,openEnd:readSite.end}} :
    !evidence || readSite ? resolveElementSpan(files,layerId,readSite) :
    {ok:!!evidence.declaration,span:evidence.declaration};
  const span = found.ok ? found.span : null;
  const src = span ? files[span.file] : null;
  const parent = Object.hasOwn(graph?.objectSemantics ?? {}, parentId) ? graph.objectSemantics[parentId] : null;
  const spanLocation = span && sourceLocation(span.file, src, span.openStart, span.openEnd);
  const mappingLocation = typeof files[mapping?.file] === 'string' && Number.isInteger(mapping.start) && Number.isInteger(mapping.end)
    ? sourceLocation(mapping.file, files[mapping.file], mapping.start, mapping.end) : null;
  const fallbackLocation = spanLocation ?? callsite ?? mappingLocation ?? definition ?? parent?.callsite ?? parent?.definition ?? null;
  const loop = generatorLocation(files, span, definition, graph, acorn);
  const tagAttrs = span ? readOpeningTagAttributes(src.slice(span.openStart, span.openEnd)) : [];
  const dynamicAttr = tagAttrs.find(attr => attr.name === 'data-dynamic');
  const declarations = new Map(tagAttrs.filter(attr => attr.valueStart != null).map(attr => {
    const start = span.openStart + attr.valueStart;
    const end = span.openStart + attr.valueEnd;
    return [attr.name, { start, end, raw: src.slice(start, end) }];
  }));
  const count = Number(dynamicCount ?? evidence?.hint?.memberCount ?? svgAttrs['data-dynamic'] ?? (dynamicAttr && src.slice(
    span.openStart + dynamicAttr.valueStart, span.openStart + dynamicAttr.valueEnd)));
  const generator = Boolean(layerKind === 'dynamic' || layerKind === 'dynamic-member' || semanticRole === 'dynamicCollection'
    || (!evidence?.node && (count > 1 || dynamicAttr || Object.hasOwn(svgAttrs, 'data-dynamic')))
    || mapping?.scopeKind === 'generator' || evidence?.hint?.origin?.inLoop || evidence?.hint?.calls?.some(c=>c.inLoop)
    || (graphCallsite?.inLoop && !graphCallsite.instanceSpec) || loop);
  const affectedInstances = [...new Set([layerId, ...(generator ? graph?.callsiteUses?.[siteKey] ?? [] : shared ? relatedInstances : [])])];
  const generatorSource = loop ?? (graphCallsite?.inLoop ? graphCallsite.generatorCallsite ?? callsite : null)
    ?? definition ?? parent?.definition ?? fallbackLocation;
  const scopeKind = generator ? 'generator' : shared ? 'definition' : mapping?.scopeKind ?? (fallbackLocation ? 'instance' : 'unmapped');
  const layerIds = [layerId, mapping?.explicitId].filter(Boolean);
  const modelProps = (model?.properties || []).filter(p => layerIds.includes(p.objectId) || p.targets?.some(id => layerIds.includes(id)));
  const bindings = modelProps.filter(p => p.kind === 'parameter');
  const staticStyles = inlineDeclarations(declarations.get('style'));

  const watchedProps = html ? [...htmlProperties].map(key=>({
    key,displayName:key,category:key==='transform'?'空间与变换':'CSS 样式',
    valueType:key==='opacity'?'scalar':inferValueType(key,current(key))
  })) : [
    { key: 'transform', displayName: '变换 (transform)', category: '空间与变换', valueType: 'transform' },
    { key: 'opacity', displayName: '不透明度 (opacity)', category: '外观与合成', valueType: 'scalar' },
    { key: 'fill', displayName: '填充 (fill)', category: '外观与合成', valueType: 'color' },
    { key: 'stroke', displayName: '描边 (stroke)', category: '外观与合成', valueType: 'color' },
    { key: 'stroke-width', displayName: '描边宽度 (stroke-width)', category: '外观与合成', valueType: 'scalar' },
    { key: 'stroke-dasharray', displayName: '虚线样式 (stroke-dasharray)', category: '外观与合成', valueType: 'discrete' },
    { key: 'stroke-dashoffset', displayName: '虚线偏移 (stroke-dashoffset)', category: '外观与合成', valueType: 'scalar' },
    { key: 'd', displayName: '矢量路径 (d)', category: '几何与路径', valueType: 'path' },
    { key: 'filter', displayName: '滤镜 (filter)', category: '裁剪与效果', valueType: 'discrete' },
    { key: 'clip-path', displayName: '裁剪路径 (clip-path)', category: '裁剪与效果', valueType: 'discrete' },
    { key: 'mask', displayName: '蒙版 (mask)', category: '裁剪与效果', valueType: 'discrete' },
    { key: 'mix-blend-mode', displayName: '混合模式 (mix-blend-mode)', category: '裁剪与效果', valueType: 'discrete' }
  ];
  const extras = html ? [] : [...Object.keys(svgAttrs), ...Object.keys(computedStyles)];
  for (const key of new Set([...tracksForLayer.map(track=>track.propertyKey),...extras])) {
    if (watchedProps.some(p => p.key === key) || /^(?:id$|class$|style$|data-|aria-|xmlns)/i.test(key)) continue;
    watchedProps.push({ key, displayName: key, category: '图层属性', valueType: inferValueType(key,current(key)) });
  }

  const observed = new Map();
  for (const effect of animResult.smilEffects ?? []) {
    if (effect.layerId !== layerId) continue;
    const key = effect.propertyKey;
    observed.set(key,{kind:'SMIL',sourceLocation:effect.sourceLocation});
    if (!watchedProps.some(p=>p.key===key))
      watchedProps.push({key,displayName:key,category:'图层属性',valueType:inferValueType(key,current(key))});
  }
  for (const effect of evidence?.node?.runtimeAnimations ?? []) {
    for (const keyframe of effect.keyframes ?? []) for (const key of Object.keys(keyframe.properties ?? {})) {
      const attribute = cssKey(key);
      observed.set(attribute,effect);
      if (!watchedProps.some(p=>p.key===attribute))
        watchedProps.push({key:attribute,displayName:attribute,category:'图层属性',valueType:inferValueType(attribute,keyframe.properties[key])});
    }
  }
  // Resolve each declaration once per inspection. A location describes
  // what produced a value, never permission to replace that declaration.
  function describeProperty(prop) {
    const { key, displayName, category, valueType } = prop;
    const runtime = current(key);
    const candidates = tracksForLayer.filter(t=>t.propertyKey===key);
    const realTrack = candidates.length===1 ? candidates[0] : null;
    const declaration = staticStyles.get(key) ?? (html ? null : declarations.get(key));
    const tween = bindings.filter(p=>p.name === 'gsap.opacity' && key === 'opacity' ||
      (key === 'transform' && ['gsap.x','gsap.y'].includes(p.name)));
    if (!realTrack && !observed.has(key) && !declaration && runtime == null && !['transform', 'opacity', 'fill', 'stroke', 'filter'].includes(key)) return;

    const descriptor = {
      id: objPerm + ':' + key, objectPermanentId: objPerm, instanceId: layerId, propertyKey: key, displayName, category, valueType,
      mechanism: 'mixedOrOpaque', animationMechanism: null, currentValue: String(runtime ?? ''),
      expressionText: null, confirmedParams: [], sourceLocation: fallbackLocation, definitionLocation: definition,
      scopeKind, affectedInstances, keyframeTrackId: null, canDirectWrite: false, canExpressionWrite: false,
      reason: '属性由运行时计算或继承样式决定，无法可靠定位单点声明'
    };
    if (generator && !realTrack && !declaration) {
      Object.assign(descriptor, {
        mechanism: 'generatorOrLoop', sourceLocation: generatorSource,
        affectedCount: Math.max(affectedInstances.length, Number.isSafeInteger(count) ? count : 0),
        currentValue: String(runtime ?? declaration?.raw ?? realTrack?.keyframes[0]?.rawValue ?? ''),
        reason: '属性由生成器或循环产生，请在生成器源码中编辑'
      });
    } else if (realTrack) {
      Object.assign(descriptor, {
        mechanism: 'realKeyframes', animationMechanism: realTrack.mechanism, valueType: realTrack.valueType,
        currentValue: String(runtime ?? realTrack.keyframes[0]?.rawValue ?? ''), expressionText: declaration?.raw ?? null,
        sourceLocation: realTrack.sourceLocation ?? fallbackLocation, keyframeTrackId: realTrack.id,
        canDirectWrite: Boolean(realTrack.editable), canExpressionWrite: false, reason: null
      });
    } else if (tween.length && new Set(tween.map(p=>p.name)).size === tween.length) {
      const params = tween.map(p=>({
        id:p.id,name:p.name,rawExpression:files[p.file].slice(p.start,p.end),editableLiteral:p.editable!==false,
        sourceLocation:sourceLocation(p.file,files[p.file],p.start,p.end)
      }));
      Object.assign(descriptor,{
        mechanism:'customFunction', animationMechanism:'procedural', confirmedParams:params,
        expressionText:params[0].rawExpression, sourceLocation:params[0].sourceLocation,
        expressionKind:'parameter',canExpressionWrite:params[0].editableLiteral,reason:'由 GSAP 补间控制，可编辑已确认的参数'
      });
    } else if (evidence?.binding?.kind==='dom') {
      const {dom,file}=evidence.binding;
      const write=dom.writes.find(w=>w.key===key);
      if (write) Object.assign(descriptor,{
        mechanism:write.literal?'staticLiteral':'customFunction',
        expressionText:files[file].slice(write.start,write.end),
        sourceLocation:sourceLocation(file,files[file],write.start,write.end),
        expressionKind:'javascript',canDirectWrite:write.literal,canExpressionWrite:!dom.blocked.includes(key) && !dom.blocked.includes('*'),
        reason:write.literal?null:'JavaScript 表达式写入该属性，可通过原生动画叠加'
      });
    } else if (declaration) {
      const { raw, start, end } = declaration;
      const classified = inspectAttributeExpression(raw, acorn);
      descriptor.sourceLocation = sourceLocation(span.file, src, start, end);
      descriptor.expressionText = raw;
      if (classified?.template && /\.m?js$/i.test(span.file) && validTemplate(raw,src[start-1],acorn)) {
        Object.assign(descriptor,{
          mechanism:shared?'sharedDefinition':'customFunction',animationMechanism:'procedural',
          expressionKind:'template',canExpressionWrite:true,reason:'该属性由多个 JavaScript 插值共同生成'
        });
      } else if (classified?.expression && ['customFunction', 'mathExpression'].includes(classified.mechanism)) {
        const { expression, params = [] } = classified;
        const exprStart = start + expression.innerStart;
        Object.assign(descriptor, {
          mechanism: shared ? 'sharedDefinition' : classified.mechanism, animationMechanism: 'procedural',
          expressionText: expression.expr, sourceLocation: sourceLocation(span.file, src, exprStart, start + expression.innerEnd),
          confirmedParams: params.map((arg, i) => {
            const pStart = exprStart + arg.start - 1;
            const pEnd = exprStart + arg.end - 1;
            return { id: 'arg-' + i, name: 'arg' + i, rawExpression: src.slice(pStart, pEnd),
              editableLiteral: literalKeyframeValue(arg) !== undefined,
              sourceLocation: sourceLocation(span.file, src, pStart, pEnd) };
          }),
          expressionKind:'javascript', canExpressionWrite: true, reason: '由源码表达式驱动，可在表达式编辑器修改'
        });
        if (!shared && !generator && !observed.has(key) && classified.mechanism==='mathExpression' &&
            raw.trim()==='${'+expression.expr+'}') {
          const equation=require('./expression-calculator.cjs').inspect({files,entry,location:descriptor.sourceLocation,
            frame,current:svgAttrs[key]??runtime,placement:evidence?.node?.hint?.placement,sourceLocation});
          if (equation) {
            const {consumer,local,...details}=equation;
            Object.assign(descriptor,details);
            if (local) {
              descriptor.expressionKind='localScalar';
              descriptor.definitionLocation=consumer;
            }
          }
        }
      } else if (!classified && !/\b(?:var|env|calc|attr|min|max|clamp)\s*\(|^(?:inherit|initial|unset|revert(?:-layer)?|currentcolor)$/i.test(raw.trim())) {
        Object.assign(descriptor, {
          mechanism: shared ? 'sharedDefinition' : 'staticLiteral', currentValue: String(runtime ?? raw),
          expressionKind:'attribute', canDirectWrite: !shared, canExpressionWrite: true,
          reason: shared ? '位于共享定义，修改将影响引用该定义的实例' : null
        });
      }
    }
    const effect = observed.get(key);
    if (effect && !realTrack) {
      descriptor.animationMechanism = effect.kind === 'CSSAnimation' ? 'cssKeyframes' :
        effect.kind === 'Animation' ? 'waapi' : effect.kind === 'SMIL' ? 'svgSMIL' : 'procedural';
      if (effect.sourceLocation) descriptor.sourceLocation = effect.sourceLocation;
      descriptor.currentValue = String(runtime ?? '');
      descriptor.reason = 'WebKit 已观察到动画，尚未验证可编辑的源码停点';
      descriptor.canExpressionWrite = false;
    }
    return {descriptor,effect,candidates,realTrack,tween};
  }
  return {watchedProps,describeProperty,span,tracksForLayer,objPerm,generator,shared,html};
}

// A literal or an immutable, verified iteration input is not a clock.
// Resolve identifiers in their own module and follow only the actual arguments
// in the trace. Do not invoke author functions to test constancy.
function constantGeometry(ev,mod,node,seen=new Set()) {
  if (!node || seen.has(node)) return false;
  const next=new Set(seen).add(node);
  const fixed=child=>constantGeometry(ev,mod,child,next);
  if (node.type==='Literal') return ['string','number','boolean'].includes(typeof node.value);
  if (node.type==='TemplateLiteral') return node.expressions.every(fixed);
  if (node.type==='UnaryExpression') return ['+','-','~','!'].includes(node.operator) && fixed(node.argument);
  if (node.type==='BinaryExpression') return fixed(node.left) && fixed(node.right);
  if (node.type!=='Identifier') return false;
  const def=mod.lookup(node);
  if (!def || def.ambiguous || def.written) return false;
  if (def.kind==='const') return fixed(def.init);
  if (!def.parameter) return false;
  const param=def.defaultValue ? mod.parents.get(def.id) : def.id;
  const fn=mod.parents.get(param);
  if (!callable(fn)) return false;
  const {origin,calls=[]}=ev.hint??{};
  if (Number.isInteger(ev.binding?.iterationIndex) && !ev.binding.composite &&
      [origin,...calls].some(c=>c?.file===mod.file && c.fnStart===fn.start && c.iterationName===node.name)) return true;
  const input=parameterOperand(ev,mod,def,fn,param);
  return !!input && constantGeometry(ev,input.module,input.input,next);
}

function parameterOperand(ev,mod,def,fn,param) {
  const index=sourceIndex(ev.files);
  const slot=fn.params.indexOf(param),calls=ev.hint?.calls??[];
  if (slot<0) return;
  const sources=[];
  for (const call of calls) {
    const module=index.moduleFor(call.file), use=expressionAt(module,call);
    if (use?.type!=='CallExpression' || index.resolve(module,use.callee)?.node!==fn) continue;
    if (use.arguments.some(a=>a.type==='SpreadElement')) return false;
    sources.push(use.arguments[slot] ? {module,input:use.arguments[slot]} : {module:mod,input:def.defaultValue});
  }
  if (sources.length===1) return sources[0];
}

function emptyAttributes(ev,mod,hole) {
  let input=hole;
  if (hole.type==='Identifier') {
    const binding=mod.lookup(hole);
    if (!binding || binding.ambiguous || binding.written) return false;
    if (binding.parameter) {
      const param=binding.defaultValue ? mod.parents.get(binding.id) : binding.id;
      const fn=mod.parents.get(param);
      input=callable(fn) && parameterOperand(ev,mod,binding,fn,param)?.input;
    } else input=binding.init;
  }
  return input?.type==='Literal' && typeof input.value==='string' && !input.value.trim();
}

const geometryNames=['cx','cy','r','x','y','width','height','rx','ry','x1','x2','y1','y2','points'];

// Check the syntactic owner as well as the attributes present on this frame.
// A postprocessor may change the opening after the template has been built.
function geometryPostprocessed(mod,literal,seen=new Set()) {
  if (!literal || seen.has(literal)) return false;
  seen.add(literal);
  for (let value=literal; value; value=mod.parents.get(value)) {
    const parent=mod.parents.get(value);
    if (!parent || callable(parent) || parent.type==='ReturnStatement') break;
    if (parent.type==='MemberExpression' && parent.object===value && ['replace','replaceAll'].includes(fieldName(parent))) {
      const pattern=mod.parents.get(parent)?.arguments?.[0];
      if (typeof pattern?.value!=='string' || !/^<\/svg\s*>$/.test(pattern.value)) return true;
    }
    if (parent.type==='VariableDeclarator') {
      const local=mod.lookup(parent.id);
      return !local || local.uses.some(use=>geometryPostprocessed(mod,use,seen));
    }
  }
  return false;
}

function geometryEvidence(ev,convert) {
  const {binding,node,files}=ev, origin=ev.hint?.origin??binding, tag=node?.tag??binding.tag;
  const props=convert ? geometryNames : ['d'];
  const reason='原几何由样式或动画控制，无法用固定路径替换';
  if (convert && !['rect','circle','ellipse','line','polyline','polygon'].includes(tag))
    return {reason:'该对象不是可转换的独立图元'};
  const style=inlineDeclarations({raw:node?.svgAttrs?.style??binding.attributes?.style??'',start:0});
  if (props.some(key=>ev.driven?.has(key) || style.has(key) || Object.hasOwn(node?.matchedStyles??{},key) ||
      node?.runtimeAnimations?.some(effect=>effect.keyframes?.some(k=>Object.hasOwn(k.properties??{},key))))) return {reason};
  if (binding.kind==='dom') return {}; // planDOMAttributes checks each removed assignment and animation.
  if (!origin || origin.dom) return {reason:'缺少原几何的源码证据'};
  if (origin.convertedFrom) return {dynamic:true};
  if (origin.parts) return {dynamic:true};
  const source=files[origin.file];
  const range=findOpeningTagEnd(source,origin.start);
  if (!range || convert && !range.selfClosing) return {reason:'无法独立转换含子节点的几何图元'};
  const attrs=readOpeningTagAttributes(source.slice(origin.start,range.openEnd));
  const markup=!/\.m?js$/i.test(origin.file);
  const module=!markup && sourceIndex(files).moduleFor(origin.file);
  const literal=module && module.at.get(origin.literalStart)?.find(n=>n.type==='TemplateLiteral' || n.type==='Literal');
  if (!markup && literal) {
    for (const hole of literal.expressions??[]) {
      if (hole.start<origin.start || hole.end>range.openEnd) continue;
      const field=attrs.find(a=>a.valueStart!=null && origin.start+a.valueStart<=hole.start && origin.start+a.valueEnd>=hole.end);
      if (!field && emptyAttributes(ev,module,hole)) continue;
      if (!field) return {reason:'开标签中有属性集合插值，无法证明所有时刻的几何来源'};
      if (['style','class','id'].includes(field.name) && !constantGeometry(ev,module,hole)) return {reason};
    }
    if (geometryPostprocessed(module,literal)) return {reason:'图形字符串在生成后还被改写，无法确认各时刻的几何输入'};
  }
  for (const key of props) {
    const fields=attrs.filter(a=>a.name===key);
    if (fields.length>1) return {reason:'原图元有同名几何声明'};
    const field=fields[0];
    const observed=node?.svgAttrs?.[key];
    if (!field) {
      if (observed!=null) return {reason:'原几何属性由未定位的代码赋值'};
      continue;
    }
    const start=origin.start+field.valueStart, end=origin.start+field.valueEnd;
    const raw=source.slice(start,end);
    if (markup && observed!=null && raw!==observed && !raw.includes('&')) return {reason};
    if (/\b(?:var|calc|env|attr|min|max|clamp)\s*\(|%|(?:\d|\.)[a-z]+$/i.test(raw) &&
        key!=='d' && !raw.includes('${')) return {reason};
    if (!markup && raw.includes('${')) {
      const expressions=literal?.expressions?.filter(e=>start<=e.start && e.end<=end);
      if (!expressions?.length || expressions.some(expr=>!constantGeometry(ev,module,expr))) return {dynamic:true};
    }
  }
  return {};
}

function readAttrSpan(src, openStart, openEnd, attrName) {
  const openTag = src.slice(openStart, openEnd);
  const attr = readOpeningTagAttributes(openTag).find(a => a.name === attrName && a.valueStart != null);
  if (!attr) return null;
  return {
    raw: openTag.slice(attr.valueStart, attr.valueEnd),
    start: openStart + attr.valueStart,
    end: openStart + attr.valueEnd,
    quote: attr.quote
  };
}

module.exports={readAttrSpan,geometryEvidence,geometryNames,singleReturn,propertyEvidence,sourceLocation,lineColAt,inferValueType,jsMemberName,
  literalKeyframeValue,validTemplate,inlineDeclarations,cssTransformActive,geometryTargets,properties,supportsAnimationProperty,
  timeScope,expressionAt,fixedReturn,compositeBinding,privateConsumer,consumptionProven};
