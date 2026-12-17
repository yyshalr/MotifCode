'use strict';

const {fieldName,walkScript}=require('./runtime/engine/source-graph.cjs');
const {localReference}=require('./runtime/engine/source-scope.cjs');

const hole='\u0001';
const plus=n=>n?.type==='BinaryExpression' && n.operator==='+';
const finite=xs=>xs.length>32 ? [hole] : [...new Set(xs)];

// Fold only literal fragments and immutable bindings. Retain every alternative
// of a conditional and preserve the proven prefix/suffix around unknown values.
function strings(graph,mod,n,budget={remaining:96}) {
  if (!n || --budget.remaining<0) return [hole];
  const expand=part=>strings(graph,mod,part,budget);
  const combine=(a,b)=>a.length*b.length>32 ? [hole] : finite(a.flatMap(x=>b.map(y=>x+y)));
  if (n.type==='Literal' && ['number','string'].includes(typeof n.value)) return [n.value];
  if (n.type==='Identifier' || n.type==='MemberExpression') {
    const resolved=graph.resolve(mod,n);
    return resolved ? strings(graph,resolved.mod,resolved.node,budget) : [hole];
  }
  if (n.type==='ConditionalExpression') return finite([...expand(n.consequent),...expand(n.alternate)]);
  if (plus(n)) return combine(expand(n.left),expand(n.right));
  if (n.type==='TemplateLiteral') {
    let values=[''];
    for (const [i,part] of n.quasis.entries()) {
      if (i) values=combine(values,expand(n.expressions[i-1]));
      values=combine(values,[part.value.cooked??hole]);
    }
    return values;
  }
  return [hole];
}

function markupPieces(graph,mod,root) {
  const pieces=[];
  const add=n=>{
    if (plus(n)) { add(n.left); add(n.right); return; }
    if (n.type==='TemplateLiteral') {
      for (const [i,q] of n.quasis.entries()) {
        if (i) insert(n.expressions[i-1]);
        pieces.push({start:q.start,raw:q.value.raw,value:q.value.cooked});
      }
    } else if (n.type==='Literal' && typeof n.value==='string') {
      pieces.push({start:n.start+1,raw:mod.text.slice(n.start+1,n.end-1),value:n.value});
    } else insert(n);
  };
  function insert(n) {
    const values=strings(graph,mod,n);
    const value=values.length===1 && !/["'<>]/.test(values[0]) ? String(values[0]) : hole;
    pieces.push({value,raw:''});
  }
  add(root);
  return pieces;
}

// Return a superset for a query, keeping the subject constraints that can
// safely be checked on markup. Ancestor relations and pseudo-classes may
// change later. Never use a possible match as a writable source address.
function possibleMatch(node,selector) {
  if (!selector || selector.includes(hole) || selector.includes('\\')) return true;
  if (selector.includes(',')) return selector.split(',').some(s=>possibleMatch(node,s));
  const subject=selector.trim().split(/[\s>+~]+/).at(-1);
  if (subject.includes(')') || subject.includes(']') && !subject.includes('[')) return true;
  const tag=/^[\w-]+/.exec(subject)?.[0];
  if (tag && tag.toLowerCase()!==node.tag.toLowerCase()) return false;
  const possible=(name,value)=>{
    const options=node.possible?.get(name);
    return options?.has(hole) || options?.has(value) || node.attrs[name]?.includes(hole);
  };
  for (const [,prefix,key] of subject.split(/[:[]/,1)[0].matchAll(/([.#])([\w-]+)/g)) {
    if (prefix==='#' && node.attrs.id!==key && !possible('id',key)) return false;
    if (prefix==='.' && !node.attrs.class?.split(/\s+/).includes(key) && !possible('class',key)) return false;
  }
  for (const [,attr,,value] of subject.matchAll(/\[([\w:-]+)=(["']?)([\w.-]+)\2\]/g)) {
    if (node.attrs[attr]!==value && !possible(attr,value)) return false;
  }
  return true;
}

// The general source index rejects written objects as constant values.
// Changing a DOM property does not rebind a const element or a const alias
// of its SVGAnimatedString. Follow just that reference for consumer analysis.
function alias(mod,n,seen=new Set()) {
  if (!n || seen.has(n)) return;
  seen.add(n);
  if (n.type==='ChainExpression') return alias(mod,n.expression,seen);
  if (n.type!=='Identifier') return n;
  const b=mod.lookup(n);
  return b && !b.ambiguous && (b.kind==='const' || !b.written) ? alias(mod,b.init,seen) : undefined;
}

// Statically expand immutable argument lists. An opaque spread may supply
// any name or value. Do not confuse its following argument with slot zero.
function argumentsOf(mod,args,seen=new Set()) {
  const out=[];
  for (const arg of args) {
    if (arg?.type!=='SpreadElement') { out.push(arg); continue; }
    const array=alias(mod,arg.argument);
    if (array?.type!=='ArrayExpression' || seen.has(array)) return out.concat([null,null,null]);
    seen.add(array);
    out.push(...argumentsOf(mod,array.elements,seen));
  }
  return out;
}

function invocation(mod,n) {
  let callee=alias(mod,n.callee),args=n.arguments,receiver;
  const field=fieldName(callee??{});
  if (field==='call' || field==='apply') {
    receiver=args[0];
    args=field==='call' ? args.slice(1) : alias(mod,args[1])?.elements??[];
    callee=alias(mod,callee.object);
  }
  if (callee?.type==='CallExpression' && fieldName(callee.callee)==='bind') {
    receiver=callee.arguments[0];
    args=[...callee.arguments.slice(1),...args];
    callee=alias(mod,callee.callee.object);
  }
  if (callee?.type!=='MemberExpression') return;
  const builtin=callee.object.type==='Identifier' && !mod.lookup(callee.object) && callee.object.name;
  return {method:fieldName(callee),builtin,receiver:alias(mod,receiver??callee.object),args:argumentsOf(mod,args)};
}

// A library may briefly mount an SVG copy to read geometry. Exclude only
// local, non-escaping measurement probes with straight-line cleanup. A
// selector, filename or a library version alone cannot establish this.
function measurementCopy(mod,node) {
  const parent=n=>mod.parents.get(n);
  const declaration=parent(node);
  if (declaration?.type!=='VariableDeclarator' || declaration.init!==node || declaration.id.type!=='Identifier') return false;
  const block=parent(parent(declaration));
  if (block?.type!=='BlockStatement' || !/Function/.test(parent(block)?.type)) return false;
  const binding=mod.lookup(declaration.id);
  if (!binding || binding.ambiguous || binding.init!==node) return false;
  let mounted,removed,container,measurement;
  for (const use of binding.uses) {
    const direct=parent(use),outer=parent(direct);
    if (direct.type==='MemberExpression' && direct.object===use) {
      if (fieldName(direct)==='style' && outer?.type==='MemberExpression' && fieldName(outer)==='display') {
        const write=parent(outer);
        if (write?.type==='AssignmentExpression' && write.left===outer && write.operator==='=' &&
            write.right.type==='Literal' && !mounted) continue;
      }
      if (outer?.type==='CallExpression' && outer.callee===direct && !outer.arguments.length &&
          ['getBBox','getBoundingClientRect'].includes(fieldName(direct)) && mounted && !removed) {
        measurement=outer;
        continue;
      }
      return false;
    }
    if (direct.type!=='CallExpression' || direct.arguments.length!==1 || direct.arguments[0]!==use ||
        direct.callee.type!=='MemberExpression' || direct.callee.object.type!=='Identifier') return false;
    const receiver=mod.lookup(direct.callee.object), method=fieldName(direct.callee);
    if (!receiver || receiver.ambiguous || receiver.written || receiver.init?.type!=='CallExpression' ||
        receiver.id.start<block.start || receiver.id.end>declaration.start) return false;
    const statement=outer?.type==='SequenceExpression' ? parent(outer) : outer;
    if (method==='appendChild' && !mounted && statement?.type==='ExpressionStatement' && parent(statement)===block) {
      mounted=direct;
      container=receiver;
    } else if (method==='removeChild' && measurement && !removed && receiver===container) {
      // removeChild returns the clone. Its result must be discarded, not returned or aliased.
      const stmt=outer?.type==='SequenceExpression' && outer.expressions[0]===direct ? parent(outer) : outer;
      if (!stmt || parent(stmt)!==block ||
          !(stmt.type==='ExpressionStatement' || stmt.type==='ReturnStatement' && stmt!==outer)) return false;
      removed=direct;
    } else return false;
  }
  if (!removed) return false;
  const allowedCalls=new Set([node,mounted,measurement]);
  for (const use of container.uses) {
    if (use.start>=removed.start) continue;
    const call=parent(use);
    if (call===mounted.callee) continue;
    if (call.type!=='CallExpression' || fieldName(call.callee)!=='appendChild' ||
        call.arguments.length!==1 || call.arguments[0]!==use) return false;
    const outer=parent(call);
    const statement=outer.type==='SequenceExpression'?parent(outer):outer;
    if (statement.type!=='ExpressionStatement' || parent(statement)!==block) return false;
    allowedCalls.add(call);
  }
  let straight=true;
  walkScript(block,n=>{
    if (n.end<=node.start || n.start>=removed.start) return false;
    if (n.type==='ReturnStatement' && n.argument===parent(removed)) return;
    if (n.type==='CallExpression' && !allowedCalls.has(n) || n.type==='NewExpression' ||
        n.type==='TaggedTemplateExpression') straight=false;
    if (/Function|^(?:If|For|While|DoWhile|Switch|With|Throw|Return|Break|Continue|Await|Yield|Conditional)/.test(n.type))
      straight=false;
  });
  return straight;
}

// A local DOM factory can rule out creation of a reference node only
// when all uses are direct calls and the tag argument is known at each call.
function factoryTags(mod,arg,values) {
  const binding=arg?.type==='Identifier' && mod.lookup(arg);
  if (!binding?.parameter || binding.ambiguous || binding.written) return values(arg);
  const fn=mod.parents.get(binding.id);
  if (fn?.type!=='FunctionDeclaration' || mod.parents.get(fn)?.type!=='BlockStatement') return [hole];
  const owner=mod.lookup(fn.id),slot=fn.params.indexOf(binding.id);
  if (slot<0 || owner?.init!==fn || owner.ambiguous || owner.written || !owner.uses.length) return [hole];
  return finite(owner.uses.flatMap(use=>{
    const call=mod.parents.get(use);
    return call?.type==='CallExpression' && call.callee===use ? values(argumentsOf(mod,call.arguments)[slot]) : [hole];
  }));
}

function scriptConsumers({mod,graph,file,document,start,includeModule,readMarkup,record,construction}) {
  const values=n=>strings(graph,mod,n);
  const query=receiver=>{
    if (receiver?.type!=='CallExpression') return;
    const method=fieldName(receiver.callee);
    if (['createElement','createElementNS','cloneNode'].includes(method)) return {fresh:true};
    const choices=values(receiver.arguments[0]);
    if (choices.length!==1 || typeof choices[0]!=='string' || choices[0].includes(hole)) return;
    if (method==='getElementById') return {id:choices[0]};
    if (method==='querySelector') return {selector:choices[0]};
  };
  function write(node,receiver,name,options,generic=false) {
    if (typeof name!=='string') return;
    record({file,document,start:start+node.start,query:query(receiver),name:name===hole?'style':name,
      generic:generic && options.length===1 && options[0]===hole,values:options});
  }
  function attrNode(n) {
    if (n?.type==='CallExpression') {
      const call=invocation(mod,n);
      if (!call) return;
      const {method,args,receiver}=call;
      const offset=method?.endsWith('NS')?1:0;
      if (method==='getAttributeNode' || method==='getAttributeNodeNS')
        return {receiver,names:values(args[offset])};
      if ((method==='getNamedItem' || method==='getNamedItemNS') && fieldName(receiver??{})==='attributes')
        return {receiver:alias(mod,receiver.object),names:values(args[offset])};
    }
    if (n?.type==='MemberExpression') {
      const attrs=alias(mod,n.object);
      if (fieldName(attrs??{})==='attributes')
        return {receiver:alias(mod,attrs.object),names:n.computed?values(n.property):[fieldName(n)]};
    }
  }
  function setMember(node,receiver,prop,options) {
    if (['innerHTML','outerHTML'].includes(prop) && options.some(value=>String(value).includes(hole))) construction([hole]);
    const attr=['value','nodeValue','textContent',hole].includes(prop) && attrNode(receiver);
    if (attr) {
      for (const name of attr.names) write(node,attr.receiver,name===hole?'href':name,options);
      return;
    }
    const field=fieldName(receiver??{});
    if ((prop==='baseVal' || prop===hole) && ['href','className'].includes(field))
      write(node,alias(mod,receiver.object),field,options);
    else if (field==='style' && prop)
      write(node,alias(mod,receiver.object),String(prop).replace(/[A-Z]/g,c=>'-'+c.toLowerCase()),options);
    else if (['className','id','href'].includes(prop)) write(node,receiver,prop,options);
    else if (prop===hole && query(receiver)) write(node,receiver,'href',options);
  }
  walkScript(mod.ast,(node,parent)=>{
    if (['ImportDeclaration','ImportExpression','ExportNamedDeclaration','ExportAllDeclaration'].includes(node.type))
      includeModule(document,localReference(file,node.source?.value));
    if (node.type==='CallExpression') {
      const call=invocation(mod,node);
      if (!call) return;
      const {method,receiver,args,builtin}=call;
      if (builtin==='Object' && method==='assign') {
        const target=alias(mod,args[0]);
        for (const source of args.slice(1)) {
          const fields=alias(mod,source)?.properties;
          if (!fields) setMember(node,target,hole,[hole]);
          for (const p of fields??[]) {
            const key=p.type==='Property' ? fieldName(p) : undefined;
            setMember(node,target,key??hole,values(p.value));
          }
        }
      }
      if (builtin==='Reflect' && method==='set')
        for (const prop of values(args[1])) setMember(node,alias(mod,args[0]),prop,values(args[2]));
      if (method==='createElement' || method==='createElementNS') construction(factoryTags(mod,args[method==='createElementNS'?1:0],values));
      if (method==='insertAdjacentHTML' || method==='parseFromString') construction([hole]);
      if (method==='cloneNode' && !measurementCopy(mod,node)) write(node,receiver,'cloneNode',[]);
      if (method==='setAttribute' || method==='setAttributeNS') {
        const offset=method==='setAttribute'?0:1;
        for (const name of values(args[offset])) write(node,receiver,name===hole?'href':name,values(args[offset+1]),name===hole);
      }
      const field=fieldName(receiver??{});
      if (field==='classList' && ['add','replace','toggle'].includes(method)) {
        const added=method==='add'?args:method==='toggle'?[args[0]]:[args[1]];
        write(node,alias(mod,receiver.object),'class',added.flatMap(values));
      }
      if (field==='style' && method==='setProperty') {
        for (const name of values(args[0])) write(node,alias(mod,receiver.object),name,values(args[1]));
      }
    }
    if (node.type==='AssignmentExpression' && node.left.type==='MemberExpression') {
      const receiver=alias(mod,node.left.object);
      const options=node.operator==='=' ? values(node.right) : [hole];
      const props=node.left.computed ? values(node.left.property) : [fieldName(node.left)];
      for (const prop of props) setMember(node,receiver,prop,options);
    }
    if (!plus(parent) && (plus(node) || node.type==='TemplateLiteral' || node.type==='Literal' && typeof node.value==='string')) {
      const pieces=markupPieces(graph,mod,node);
      if (pieces.some(p=>/<[A-Za-z]/.test(p.value))) readMarkup(node,pieces);
    }
  });
}

module.exports={scriptConsumers,possibleMatch};
