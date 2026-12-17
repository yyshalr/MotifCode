'use strict';

// A scene dispatch table is stronger evidence than the first and last
// frames on which a role was seen. Resolve the table, the section clock,
// the shared compositing slot and the actual emitter before enabling edits.
const path=require('node:path').posix;
const {sourceIndex,walkScript,callable,fieldName}=require('./runtime/engine/source-graph.cjs');
const source=(mod,node)=>mod.text.slice(node.start,node.end);
const is=(mod,node,b)=>!!b && node?.type==='Identifier' && mod.lookup(node)===b;
function ret(fn) {
  if (!callable(fn) || fn.async || fn.generator) return;
  if (fn.body.type!=='BlockStatement') return fn.body;
  const last=fn.body.body.at(-1);
  if (last?.type==='ReturnStatement') return last.argument;
}
const fields=node=>node?.type==='ObjectExpression' && node.properties.every(p=>
  p.type==='Property' && p.kind==='init' && !p.method && !p.computed && fieldName(p)!=='__proto__')
    ? new Map(node.properties.map(p=>[fieldName(p),p.value])):null;
const member=(mod,n,b,key)=>n?.type==='MemberExpression' && is(mod,n.object,b) && fieldName(n)===key;
const inside=(node,container)=>node && container && node.start>=container.start && node.end<=container.end;
const layouts=new WeakMap();

function declarations(fn) {
  if (fn?.body?.type!=='BlockStatement') return [];
  return fn.body.body.filter(s=>s.type==='VariableDeclaration' && s.kind==='const')
    .flatMap(s=>s.declarations).filter(d=>d.id.type==='Identifier');
}

function lookupTable(index,mod,node,map=new Map(),seen=new Set()) {
  const target=index.resolve(mod,node);
  if (target?.node.type!=='ObjectExpression' || seen.has(target.node)) return;
  seen.add(target.node);
  for (const prop of target.node.properties) {
    if (prop.type==='SpreadElement') {
      if (!lookupTable(index,target.mod,prop.argument,map,seen)) return;
    } else {
      const key=fieldName(prop), fn=index.resolve(target.mod,prop.value);
      if (prop.kind!=='init' || prop.computed || !key || key==='__proto__' || !callable(fn?.node) || map.has(key)) return;
      map.set(key,fn);
    }
  }
  return map;
}

function stageSlot(index,fn,count) {
  const {mod,node}=fn;
  if (!ret(node) || node.params.length!==count+1 || node.params[0].type!=='Identifier' ||
      node.body.type!=='BlockStatement') return;
  const c=mod.lookup(node.params[0]);
  if (!c || c.written || c.ambiguous) return;
  for (const {id,init} of declarations(node)) {
    const primary=init?.operator==='??'?init.left:null;
    const secondary=primary?init.right:init;
    if (secondary?.type!=='MemberExpression' || !secondary.computed ||
        !member(mod,secondary.property,c,'section')) continue;
    if (primary && !(primary.type==='MemberExpression' && primary.computed && member(mod,primary.property,c,'mode'))) continue;
    const stages=lookupTable(index,mod,secondary.object);
    const modes=primary?lookupTable(index,mod,primary.object):new Map();
    const dispatch=mod.lookup(id);
    if (!stages || !modes || !dispatch || dispatch.written || dispatch.ambiguous) return;
    if (node.body.body.slice(0,-1).some(n=>n.kind!=='const' && !(n.type==='IfStatement' && !n.alternate &&
        n.test.operator==='!' && is(mod,n.test.argument,dispatch) && n.consequent.type==='ThrowStatement'))) return;
    const calls=dispatch.uses.map(use=>mod.parents.get(use)).filter(p=>p?.type==='CallExpression' && is(mod,p.callee,dispatch));
    if (calls.length!==(count?2:1) || calls.some((p,i)=>!is(mod,p.arguments[0],c) || p.optional ||
        p.arguments.length!==(i===0?count+1:1))) return;
    const call=calls.at(-1);
    let slot=call;
    if (count) {
      const branch=mod.parents.get(calls[0]);
      let suffix=call;
      for (let i=1;i<=count;i++) {
        const extra=node.params[i], port=mod.lookup(extra.left);
        const next=mod.parents.get(suffix);
        if (extra.type!=='AssignmentPattern' || extra.right.value!=='' || !port || port.written || port.ambiguous ||
            next?.operator!=='+' || next.left!==suffix || !is(mod,next.right,port) ||
            !is(mod,calls[0].arguments[i],port) || port.uses.length!==2) return;
        suffix=next;
      }
      if (branch?.type!=='ConditionalExpression' || branch.consequent!==calls[0] || branch.alternate!==suffix ||
          branch.test.operator!=='===' ||
          !is(mod,branch.test.left,dispatch) || branch.test.right.type!=='MemberExpression' ||
          mod.lookup(branch.test.right.object)!==mod.lookup(secondary.object)) return;
      slot=branch;
    }
    const group=mod.parents.get(slot);
    if (group?.type!=='CallExpression' || group.arguments[1]!==slot || !inside(group,ret(node))) return;
    const wrapper=index.resolve(mod,group.callee), template=ret(wrapper?.node);
    const arg=wrapper?.node.params?.[1];
    if (!arg || arg.type!=='Identifier' || wrapper.mod.lookup(arg)?.uses.length!==1 ||
        !inside(wrapper.mod.lookup(arg).uses[0],template)) return;
    return {mod,node,call,slot,stages,modes,table:source(mod,secondary.object),dispatch:id.name};
  }
}

// Match the actual half-open lookup, not just table-like names. The
// per-cut predicate must bind the same section and time as the assembler.
function lookupRow(mod,init,table,clock,section) {
  if (init?.operator!=='??') return;
  const {left:select,right:last}=init;
  const method=(n,key)=>n?.type==='CallExpression' && !n.optional && n.arguments.length===1 &&
    !n.callee.optional && member(mod,n.callee,table,key);
  if (!method(select,'find') || !method(last,'at') ||
      last.arguments[0].operator!=='-' || last.arguments[0].argument?.value!==1) return;
  const fn=select.arguments[0];
  if (fn.type!=='ArrowFunctionExpression' || fn.async || !fn.expression ||
      fn.params.length!==1 || fn.params[0].type!=='Identifier') return;
  const row=mod.lookup(fn.params[0]);
  let check=fn.body;
  if (section) {
    if (check.operator!=='&&' || check.left.operator!=='===' || !member(mod,check.left.left,row,'section') ||
        !member(mod,check.left.right,section,'id')) return;
    check=check.right;
  }
  if (check.operator!=='<' || !member(mod,check.right,row,'end') || check.left.type!=='Identifier' ||
      clock && !is(mod,check.left,clock)) return;
  return mod.lookup(check.left);
}

// Only a direct section lookup with an affine local clock is admitted.
// Early returns must either reject non-finite input or declare an excluded
// interval. Ask WebKit for their real constant values, never evaluate JS here.
function inspectLayout(files,entry) {
  const index=sourceIndex(files), main=index.exported(entry,'frameSVG');
  if (!main || !ret(main.node) || main.mod.file!==entry || main.node.params.length!==1 ||
      main.node.params[0].type!=='Identifier' || main.node.body.type!=='BlockStatement' ||
      !main.mod.exports.has('sections') || !main.mod.exports.has('cuts')) return;
  const {mod,node}=main;
  const sections=mod.lookup(node,'sections'),cuts=mod.lookup(node,'cuts');
  if (!preparedTable(sections) || !preparedTable(cuts)) return;
  const decl=declarations(node);
  const section=decl.find(d=>lookupRow(mod,d.init,sections));
  if (!section) return;
  const global=mod.lookup(node.params[0]), clock=lookupRow(mod,section.init,sections);
  if (!global || global.written || !clock || clock.written) return;
  if (clock!==global) {
    const clamp=clock.init, fn=index.resolve(mod,clamp?.callee);
    if (clamp?.type!=='CallExpression' || !is(mod,clamp.arguments[0],global) || clamp.arguments[1]?.value!==0 ||
        clamp.arguments[2]?.name!=='duration' || !callable(fn?.node)) return;
    const form=ret(fn.node), args=fn.node.params.map(p=>fn.mod.lookup(p.left??p));
    if (!form || !/^Math\.min\(/.test(source(fn.mod,form)) || !is(fn.mod,form.arguments?.[0],args[2]) ||
        form.arguments[1]?.callee?.property?.name!=='max' || !is(fn.mod,form.arguments[1].arguments[0],args[1]) ||
        !is(fn.mod,form.arguments[1].arguments[1],args[0])) return;
  }
  const excluded=[];
  for (const line of node.body.body.slice(0,-1)) {
    if (line.type==='VariableDeclaration' && line.kind==='const') continue;
    if (line.type!=='IfStatement' || line.alternate) return;
    const test=line.test;
    if (test.operator==='!' && test.argument.callee?.object?.name==='Number' &&
        test.argument.callee.property.name==='isFinite' && is(mod,test.argument.arguments[0],global) &&
        line.consequent.type==='ThrowStatement') continue;
    const exit=line.consequent.type==='BlockStatement'?line.consequent.body.at(-1):line.consequent;
    if (exit?.type!=='ReturnStatement' || test.operator!=='&&' || test.left.operator!=='>=' || test.right.operator!=='<' ||
        !is(mod,test.left.left,clock) || !is(mod,test.right.left,clock)) return;
    const range=[test.left.right,test.right.right];
    if (!range.every(v=>{
      if (Number.isFinite(v.value)) return true;
      const key=v.type==='Identifier'?v:v.type==='MemberExpression' && fieldName(v)?v.object:null;
      const b=key && mod.lookup(key);
      return b && !b.written && !b.ambiguous && !inside(b.id,node);
    })) return;
    excluded.push('['+range.map(n=>source(mod,n)).join(',')+']');
  }
  const candidates=decl.filter(d=>d.init?.type==='CallExpression' && is(mod,d.init.arguments[0],clock) &&
    is(mod,d.init.arguments[1],mod.lookup(section.id)));
  const [scene]=candidates;
  if (candidates.length!==1 || mod.lookup(scene.id)?.uses.length!==1 || !inside(mod.lookup(scene.id).uses[0],ret(node))) return;
  const assembler=index.resolve(mod,scene.init.callee);
  if (!assembler || assembler.mod!==mod || !ret(assembler.node) || assembler.node.params.length!==2 ||
      !assembler.node.params.every(p=>p.type==='Identifier') || assembler.node.body.type!=='BlockStatement' ||
      assembler.node.body.body.slice(0,-1).some(n=>n.kind!=='const')) return;
  const call=ret(assembler.node);
  if (call?.type!=='CallExpression' || !call.arguments.length || call.arguments.length>65) return;
  const context=fields(call.arguments[0]), stage=index.resolve(mod,call.callee);
  if (!context || !stage) return;
  const time=mod.lookup(assembler.node.params[0]), s=mod.lookup(assembler.node.params[1]);
  const cut=declarations(assembler.node).find(d=>lookupRow(mod,d.init,cuts,time,s));
  if (!cut || !member(mod,context.get('mode'),mod.lookup(cut.id),'mode')) return;
  const local=context.get('local');
  if (!time || !s || time.written || s.written || !is(mod,context.get('t'),time) ||
      !member(mod,context.get('section'),s,'id') || local?.operator!=='-' ||
      !is(mod,local.left,time) || !member(mod,local.right,s,'start')) return;
  const host=stageSlot(index,stage,call.arguments.length-1);
  if (!host) return;
  const probe='JSON.stringify({sections:sections.map(({id,start,end})=>({id,start,end})),'+
    'cuts:cuts.map(({section,mode,start,end})=>({section,mode,start,end})),excluded:['+excluded.join(',')+']})';
  return {entry,index,mod,call,scene,host,context,time,s,assembler:assembler.node,probe,excluded};
}

function layout(files,entry) {
  if (!files[entry]?.includes('sections') || !files[entry].includes('cuts')) return;
  if (layouts.get(files)?.entry===entry) return layouts.get(files).value;
  const value=inspectLayout(files,entry);
  layouts.set(files,{entry,value});
  return value;
}

function tableFor(shape,text,duration) {
  if (!shape || !text || typeof text!=='string' || text.length>2000000) return;
  let data;
  try { data=JSON.parse(text); } catch { return; }
  const {sections,cuts,excluded}=data??{};
  function contiguous(rows) {
    return Array.isArray(rows) && rows.length>0 && rows.length<=20000 &&
      rows.every((row,i)=>row && Number.isFinite(row.start) && Number.isFinite(row.end) &&
        row.start<row.end && row.start===(i?rows[i-1].end:0)) && rows.at(-1).end===duration;
  }
  if (!contiguous(sections) || !contiguous(cuts) || !Array.isArray(excluded) || excluded.length!==shape.excluded.length ||
      excluded.some(r=>!Array.isArray(r) || r.length!==2 || !r.every(Number.isFinite) || !(r[0]<r[1])) ||
      new Set(sections.map(s=>s.id)).size!==sections.length) return;
  const byId=new Map(sections.map(s=>[s.id,s]));
  const routes=new Map();
  for (const cut of cuts) {
    const s=byId.get(cut.section);
    if (!s || cut.start<s.start || cut.end>s.end || typeof s.id!=='string') return;
    const fn=shape.host.modes.get(cut.mode)??shape.host.stages.get(s.id);
    if (fn) {
      if (!routes.has(fn.node)) routes.set(fn.node,[]);
      routes.get(fn.node).push(cut);
    }
  }
  return {sections,cuts,excluded,routes};
}

// An exported array may be populated once at module initialization. Do not
// authorize a clock if a render callback mutates it or calls an unknown method.
function preparedTable(b) {
  if (!b || b.ambiguous || b.kind!=='const' || !['cuts','sections'].includes(b.id.name) ||
      !b.mod.exports.has(b.id.name) || b.mod.parents.get(b.mod.parents.get(b.id))?.kind!=='const') return false;
  for (const ref of b.uses) {
    let p=b.mod.parents.get(ref);
    if (p?.type!=='MemberExpression') return false;
    const access=p;
    let changed=false;
    while (p && !callable(p)) {
      const outer=b.mod.parents.get(p);
      if (outer?.left===p && outer.type==='AssignmentExpression' || outer?.type==='UpdateExpression' || outer?.operator==='delete' ||
          outer?.type==='CallExpression' && outer.callee===p && !['at','find','indexOf','map','filter','flatMap'].includes(fieldName(access)))
        changed=true;
      p=outer;
    }
    if (p && changed) return false;
  }
  return true;
}

// Restrict the moved closure to scalar math, immutable captured data and
// synchronous factories. A local counter in a string replacement is fine.
// Writing through a member or calling an unresolved factory is not.
const pureMethods=new Set(['map','join','replace','includes','toFixed','find','at','slice']);
const scalarMath=/^(abs|round|floor|ceil|sqrt|min|max|trunc|pow|sin|cos|tan|atan2|log|hypot|exp|expm1|sign)$/;
const globals=new Set(['Math','String','Number','Object','Array','undefined','Infinity','NaN']);
// A const reference alone does not make the object it points at immutable.
// Inspect all users of a captured literal, including the other scene functions.
// Direct assignments to fields are already marked as writes by the index.
function immutableData(b) {
  if (!['ArrayExpression','ObjectExpression'].includes(b.init?.type)) return true;
  return b.uses.every(ref=>{
    const {mod}=b;
    let part=ref, outer=mod.parents.get(part);
    if (outer?.type==='CallExpression' && outer.arguments.length===1 && outer.arguments[0]===ref &&
        outer.callee.object?.name==='Object' && !mod.lookup(outer.callee.object) &&
        ['keys','entries','values'].includes(fieldName(outer.callee))) {
      const entries=fields(b.init);
      return !!entries && [...entries.values()].every(n=>n.type==='Literal' && !n.regex);
    }
    while (outer?.type==='MemberExpression' && outer.object===part) {
      part=outer;
      outer=mod.parents.get(part);
    }
    return part!==ref && (outer?.callee!==part || pureMethods.has(fieldName(part)));
  });
}
function independent(index,mod,expression,owner,known=new Set()) {
  let valid=true;
  function inspect(m,root,scope) {
    if (known.has(root)) return;
    known.add(root);
    if (known.size>500 || root.async || root.generator) {valid=false;return;}
    walkScript(root,(n,parent)=>{
      if (!valid) return false;
      if (['ThisExpression','NewExpression','AwaitExpression','YieldExpression','TaggedTemplateExpression','ImportExpression',
        'ThrowStatement','WithStatement','DebuggerStatement','MetaProperty'].includes(n.type) ||
        n.operator==='delete' || n.type==='Property' && n.kind!=='init') valid=false;
      if (n.type==='AssignmentExpression' || n.type==='UpdateExpression') {
        const target=n.left??n.argument;
        if (target.type!=='Identifier' || !inside(m.lookup(target)?.id,scope)) valid=false;
      }
      // A member can escape as a callback without a direct CallExpression.
      if (n.type==='MemberExpression' && n.object.name==='Math' && !m.lookup(n.object)) {
        const key=fieldName(n);
        if (!scalarMath.test(key) && !Number.isFinite(Math[key])) valid=false;
      }
      if (n.type==='CallExpression') {
        const callee=n.callee;
        if (callee.type==='MemberExpression') {
          const name=fieldName(callee), who=callee.object;
          if (who.name==='Math' && !m.lookup(who)) {
            if (!scalarMath.test(name)) valid=false;
          } else if (!(who.name==='Array' && !m.lookup(who) && name==='from') && !pureMethods.has(name)) valid=false;
        } else if (callee.type==='Identifier' && !m.lookup(callee) && ['String','Number'].includes(callee.name)) {
          // scalar conversion
        } else {
          const fn=index.resolve(m,callee);
          if (callable(fn?.node)) inspect(fn.mod,fn.node,fn.mod===m && inside(fn.node,scope)?scope:fn.node);
          else if (!inside(m.lookup(callee)?.id,scope) || scope===owner) valid=false;
        }
      }
      if (n.type!=='Identifier' || parent && !parent.computed &&
          (parent.property===n || parent.key===n && !parent.shorthand)) return;
      const b=m.lookup(n);
      if (!b) {
        if (!globals.has(n.name)) valid=false;
        return;
      }
      if (b.id===n || inside(b.id,scope)) return;
      if (!b.ambiguous && preparedTable(b)) return;
      if (b.ambiguous || b.written || !immutableData(b)) { valid=false;return; }
      if (b.from?.endsWith('.json')) return;
      const ref=b.kind==='const' && b.init?{mod:m,node:b.init}:index.resolve(m,n);
      if (!ref) { valid=false;return; }
      if (callable(ref.node)) inspect(ref.mod,ref.node,ref.node);
      else if (b.kind==='const' || b.from) inspect(ref.mod,ref.node,ref.node);
      else valid=false;
    });
  }
  inspect(mod,expression,owner);
  return valid;
}

// Slice only the immutable local declarations actually read by a factory.
// Copying the whole parent would re-run unrelated drawing and shared state.
function dependencies(shape,mod,owner,roots,parameters) {
  const needed=new Set(), visiting=new Set(), checked=new Set();
  let valid=true;
  function scan(root) {
    if (!valid || !independent(shape.index,mod,root,owner,checked)) {valid=false;return;}
    walkScript(root,(n,parent)=>{
      if (n.type!=='Identifier' || parent && !parent.computed && (parent.property===n || parent.key===n && !parent.shorthand)) return;
      const b=mod.lookup(n);
      if (!b || !inside(b.id,owner) || inside(b.id,root) || parameters.has(b) || needed.has(b)) return;
      if (b.kind!=='const' || !b.init || b.written || b.ambiguous || visiting.has(b) || b.id.start>n.start) {
        valid=false;return;
      }
      visiting.add(b);
      scan(b.init);
      visiting.delete(b);
      needed.add(b);
    });
  }
  roots.forEach(scan);
  if (!valid) return;
  return [...needed].sort((a,b)=>a.id.start-b.id.start);
}

function consumedFields(shape,mod,body,param,locals) {
  const keys=new Set();
  for (const read of param.uses) {
    if (![body,...locals.map(b=>b.init)].some(n=>inside(read,n))) continue;
    const parent=mod.parents.get(read);
    if (parent.type==='MemberExpression' && fieldName(parent)!=null) {
      keys.add(fieldName(parent));
      continue;
    }
    if (parent!==body || body.arguments[0]!==read) return;
    const draw=shape.index.resolve(mod,body.callee);
    if (!draw || draw.node.params?.[0]?.type!=='Identifier') return;
    const record=draw.mod.lookup(draw.node.params[0]);
    for (const use of record.uses) {
      const field=draw.mod.parents.get(use);
      if (field.type!=='MemberExpression' || fieldName(field)==null) return;
      keys.add(fieldName(field));
    }
  }
  if (!keys.size || [...keys].some(k=>!shape.context.has(k))) return;
  const args=[...keys].map(k=>shape.context.get(k));
  const providers=dependencies(shape,shape.mod,shape.assembler,args,new Set([shape.time,shape.s]));
  if (providers) return {providers,keys:[...keys]};
}

function isolate(shape,fn,section,branch) {
  if (branch.type!=='IfStatement' || branch.alternate || branch.consequent.type!=='BlockStatement' ||
      !['<','>','>='].includes(branch.test.operator) || !Number.isFinite(branch.test.right.value)) return;
  const {mod,node}=fn;
  let exits=false;
  walkScript(node.body,n=>{
    if (callable(n)) return false;
    if (n.type==='ReturnStatement' && n!==node.body.body.at(-1) || n.type==='ThrowStatement') exits=true;
  });
  if (exits) return;
  const parameter=mod.lookup(node.params[0]), local=mod.lookup(branch.test.left);
  if (!local || local.kind!=='const' || local.written || !member(mod,local.init,parameter,'local')) return;
  const threshold=section.start+branch.test.right.value;
  if (!(threshold>section.start && threshold<section.end) || threshold-section.start!==branch.test.right.value) return;
  const strict=branch.test.operator==='>';
  const start=branch.test.operator==='<'?section.start:strict?require('./validation-plan.cjs').adjacentTime(threshold,true):threshold;
  const end=branch.test.operator==='<'?threshold:section.end;
  const line=branch.consequent.body.at(-1), append=line?.expression;
  if (line?.type!=='ExpressionStatement' || append.operator!=='+=' || append.left.type!=='Identifier') return;
  const output=mod.lookup(append.left), result=ret(node);
  const sameRoot=result?.type==='BinaryExpression' && result.operator==='+'?result.left:result;
  if (!output || output.kind!=='let' || !is(mod,sameRoot,output) ||
      output.uses.some(u=>u!==sameRoot && (mod.parents.get(u)?.operator!=='+=' || mod.parents.get(u).left!==u))) return;
  const tail=append.right.operator==='+'?append.right.right:append.right;
  if (tail.type!=='CallExpression' || tail.arguments.length!==3 || !is(mod,tail.arguments[0],parameter) ||
      typeof tail.arguments[1].value!=='string') return;
  const motion=tail.arguments[2], value=shape.index.resolve(mod,motion);
  if (!fields(motion) && !(value?.mod===mod && callable(value.node) && inside(value.node,branch) &&
      value.node.params.length===1 && value.node.params[0].type==='Identifier' && fields(ret(value.node)))) return;
  const locals=dependencies(shape,mod,node,[tail],new Set([parameter]));
  if (!locals) return;
  const consumed=consumedFields(shape,mod,tail,parameter,locals);
  if (!consumed) return;
  return {shape,fn,section,branch,line,append,output,body:tail,locals,...consumed,
    label:tail.arguments[1].value,start,end,strict};
}

// Each lifted argument is proved through both dispatch branches, down
// to the single append in the originating function. Retain that append as
// the identity anchor for its first window. New halves own separate guards.
function liftedRoles(shape,fn,section,data,tools) {
  const {host,mod,time,call}=shape, owner=fn.mod;
  const roles=[];
  for (let i=1;i<call.arguments.length;i++) {
    const extra=fn.node.params[i], port=owner.lookup(extra?.left);
    if (extra?.type!=='AssignmentPattern' || extra.right.value!=='' || port?.uses.length!==1 ||
        port.written || port.ambiguous) return;
    const append=owner.parents.get(port.uses[0]), line=owner.parents.get(append);
    const output=owner.lookup(append.left), returned=ret(fn.node);
    if (append.operator!=='+=' || append.right!==port.uses[0] || line?.type!=='ExpressionStatement' ||
        owner.parents.get(line)!==fn.node.body || output?.kind!=='let' ||
        !is(owner,returned?.operator==='+'?returned.left:returned,output)) return;
    const role={position:line.start,slot:host.node.params[i].left.name,items:[]};
    const stack=[call.arguments[i]];
    while (stack.length) {
      const n=stack.pop();
      if (n.type==='BinaryExpression' && n.operator==='+') { stack.push(n.right,n.left);continue; }
      if (n.type!=='ConditionalExpression' || n.alternate.value!=='' || n.consequent.type!=='CallExpression') return;
      const body=n.consequent, domain=tools.bounds(mod,n.test,time,null,null,true);
      const target=shape.index.resolve(mod,body.callee), draw=ret(target?.node);
      const factory=draw?.type==='CallExpression' && shape.index.resolve(mod,draw.callee);
      const tail=ret(factory?.node), label=tail?.arguments?.[1]?.value;
      if (!domain || !target || target.mod!==mod || factory?.mod!==owner || body.arguments.length!==1 ||
          typeof label!=='string' || !independent(shape.index,mod,target.node,target.node)) return;
      if (role.target && role.target!==target.node) return;
      role.target=target.node;
      const clock=tools.driver(mod,body,time);
      if (clock.kind!=='affine' || clock.reason) return;
      const item={type:'guard',mod,sourceMod:mod,anchor:n,body,domain,time,clock,parent:{rate:1,offset:0},
        scene:{section,data,host},label};
      if (!role.items.length) item.ledgerPosition={file:owner.file,start:line.start,end:line.start};
      role.items.push(item);
    }
    if (roles.length && roles.at(-1).position>=role.position) return;
    roles.push(role);
  }
  return roles;
}

function discoverScenes(files,entry,duration,table,tools) {
  const shape=layout(files,entry), data=tableFor(shape,table,duration);
  if (!data) return [];
  const {host,time,call}=shape;
  const key=call.arguments.length>1 ? fieldName(host.slot.test.right) : null;
  const candidates=[];
  for (const section of data.sections) {
    if (key && key!==section.id) continue;
    const fn=host.stages.get(section.id);
    if (!fn || fn.node.params.length!==call.arguments.length || fn.node.params[0].type!=='Identifier' ||
        fn.node.body.type!=='BlockStatement') continue;
    const rows=data.routes.get(fn.node);
    if (!rows || rows[0].start!==section.start || rows.at(-1).end!==section.end || rows.some(c=>c.section!==section.id) ||
        data.cuts.some(c=>c.section===section.id && !rows.includes(c)) ||
        data.excluded.some(([a,b])=>a<section.end && b>section.start) ||
        fn.node.body.body.slice(0,-1).some(n=>n.type==='ReturnStatement')) continue;
    const ports=liftedRoles(shape,fn,section,data,tools);
    if (!ports) continue;
    const roles=[...ports];
    for (const statement of fn.node.body.body) {
      const actor=isolate(shape,fn,section,statement);
      if (!actor) continue;
      const {start,end,body,branch,strict,label}=actor;
      const domain={start:{value:start,strict},end:{value:end}};
      const clock={kind:'affine',origin:0,rate:1,offset:0};
      const item={type:'scene',sourceMod:fn.mod,mod:fn.mod,anchor:branch,body,time,parent:{rate:1,offset:0},domain,clock,
        scene:{section,data,host,actor,ports},label,ledgerPosition:{file:fn.mod.file,start:branch.end,end:branch.end}};
      roles.push({position:branch.start,items:[item]});
    }
    if (roles.length) candidates.push(roles);
  }
  // One composition slot may carry independent actors of its own stage.
  // A second originating stage requires a separate proven dispatch route.
  if (candidates.length!==1) return [];
  const items=candidates[0].sort((a,b)=>a.position-b.position).flatMap(r=>r.items);
  items.forEach((p,i)=>{ p.projection={...tools.describe(p,i),type:'scene',label:p.label}; });
  return items;
}

function safeWindow(item,window) {
  const {data,section}=item.scene;
  if (data.excluded.some(([a,b])=>a<window.end && b>window.start)) return false;
  const {origin,offset,rate}=window.clock;
  const sourceAt=t=>(t-origin)*rate+offset;
  // The source context is defined within the originating section. Do not
  // fabricate a state from a different chapter or a bypassed render branch.
  const first=sourceAt(window.start), last=sourceAt(window.end);
  return first>=section.start && first<section.end && last>=section.start && last<=section.end &&
    data.cuts.filter(row=>row.start<window.end && row.end>window.start)
      .every(row=>item.scene.host.modes.has(row.mode) || item.scene.host.stages.has(row.section));
}

// Route a single piece of markup through the common composition. Keep it
// at the original paint slot in the source scene and at the front of the
// destination scene, under the live camera and below later overlays.
function lift(roles,{edit,insert,check}) {
  const {actor,ports}=roles[0].item.scene;
  const {shape,fn,section}=actor, {host,mod,time,s,call}=shape, owner=fn.mod;
  check(roles.every(r=>r.item.scene.actor.fn.node===fn.node),'不同父场景不能共用同一合成位置');
  const texts=[...new Set([mod,owner,host.mod])].map(m=>m.text);
  const names=new Set();
  function fresh(base) {
    let name=base;
    for (let i=2;names.has(name) || texts.some(t=>t.includes(name));i++) name=base+i;
    names.add(name);
    return name;
  }
  const changes=[], target=JSON.stringify(section.id);
  const actors=roles.map(r=>r.item.scene.actor);
  // A moved initializer cannot remain live in the original role. Group
  // adjacent declarators so a shared const statement is edited only once.
  const removed=new Set(), statements=new Set(), erase=new Set();
  const locals=[...new Set(actors.flatMap(a=>a.locals))].sort((a,b)=>b.id.start-a.id.start);
  for (const b of locals) if (b.uses.every(u=>actors.some(a=>inside(u,a.body)) || [...removed].some(d=>inside(u,d)))) {
    const declaration=owner.parents.get(b.id);
    removed.add(declaration);
    statements.add(owner.parents.get(declaration));
  }
  for (const {branch,append,body} of actors) if (append.right===body &&
      branch.consequent.body.slice(0,-1).every(line=>line.kind==='const' && line.declarations.every(d=>removed.has(d)))) {
    erase.add(branch);
    for (const line of branch.consequent.body) statements.delete(line);
  }
  for (const statement of statements) {
    const list=statement.declarations;
    if (list.every(d=>removed.has(d))) { changes.push(edit(owner,statement,''));continue; }
    for (let i=0;i<list.length;) {
      if (!removed.has(list[i])) { i++;continue; }
      const first=i;
      while (removed.has(list[i])) i++;
      const range=first===0 ? {start:list[0].start,end:list[i].start} :
        {start:list[first-1].end,end:list[i-1].end};
      changes.push(edit(owner,range,''));
    }
  }

  const declarations=(m,bindings)=>bindings.map(b=>'  const '+b.id.name+' = '+source(m,b.init)+';\n').join('');
  const parameter=fn.node.params[0].name, t=time.id.name, parent=s.id.name;
  const additions=[], draws=[], providers=[];
  roles.sort((a,b)=>a.item.anchor.start-b.item.anchor.start);
  for (const {item,windows} of roles) {
    const {body,branch,line,append,output,locals,providers:inputs,keys,label}=item.scene.actor;
    const suffix=label.replace(/[^a-zA-Z0-9_]+(\w?)/g,(_,c)=>c.toUpperCase()).slice(0,48)||'Layer';
    const name=suffix[0].toUpperCase()+suffix.slice(1);
    const draw=fresh('draw'+name), sample=fresh('sample'+name), slot=fresh('layer'+name);
    if (erase.has(branch)) changes.push(edit(owner,branch,''));
    else if (append.right===body) changes.push(edit(owner,line,''));
    else changes.push(edit(owner,{start:append.right.left.end,end:append.right.end},''));
    const write=insert(owner,branch.end,'\n  '+output.id.name+' += '+slot+';');
    write.placementAnchor=3;
    changes.push(write);
    draws.push(`\n\n${owner===mod?'':'export '}function ${draw}(${parameter}) {\n`+declarations(owner,locals)+
      `  return ${source(owner,body)};\n}`);
    const values=keys.map(k=>JSON.stringify(k)+': '+source(mod,shape.context.get(k))).join(', ');
    if (owner!==mod) {
      const file=path.relative(path.dirname(mod.file),owner.file);
      providers.push(`\n\nimport { ${draw} } from ${JSON.stringify(file.startsWith('.')?file:'./'+file)};`);
    }
    providers.push(`\n\nfunction ${sample}(${t}) {\n  const ${parent} = sections.find(section => section.id === ${target});\n`+
      declarations(mod,inputs)+`  return ${draw}({${values}});\n}`);
    const render=windows.map((w,i)=>{
      const {origin,rate,offset}=w.clock;
      const from=i===0 && item.domain.start.strict?'> '+require('./validation-plan.cjs').adjacentTime(w.start,false):'>= '+w.start;
      return `(${t} ${from} && ${t} < ${w.end} ? ${sample}((${t} - (${origin})) * ${rate} + (${offset})) : "")`;
    }).join(' + ');
    additions.push({position:branch.start,slot,render});
  }
  changes.push(insert(owner,fn.node.end,draws.join('')),insert(mod,shape.assembler.end,providers.join('')));

  // Thread only the newly selected arguments through the common camera.
  // Order is the author's paint order, independent of the order of edits.
  const ordered=ports.concat(additions).sort((a,b)=>a.position-b.position);
  const original=source(host.mod,host.call);
  const withSlots=original.slice(0,-1)+ordered.map(r=>', '+r.slot).join('')+')';
  const alternate=original+ordered.map(r=>' + '+r.slot).join('');
  const branch=`${host.dispatch} === ${host.table}[${target}] ? ${withSlots} : ${alternate}`;
  changes.push(edit(host.mod,host.slot,ports.length?branch:'('+branch+')'));
  for (let i=0;i<=ports.length;i++) {
    const newPorts=additions.filter(r=>r.position>(ports[i-1]?.position??-1) && r.position<(ports[i]?.position??Infinity));
    if (!newPorts.length) continue;
    const params=newPorts.map(p=>', '+p.slot+' = ""').join('');
    changes.push(insert(host.mod,host.node.params[i].end,params),insert(owner,fn.node.params[i].end,params));
    const at=i===0?call.arguments[0].end:i===ports.length?call.end-1:
      mod.text.lastIndexOf(',',call.arguments[i+1].start);
    check(at>=call.arguments[i].end,'无法定位原有合成参数的分隔符');
    changes.push(insert(mod,at,newPorts.map(p=>', '+p.render).join('')));
  }
  return changes;
}

module.exports={layout,discoverScenes,lift,safeWindow};
