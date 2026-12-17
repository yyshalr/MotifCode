'use strict';

const {sourceIndex,fieldName}=require('./runtime/engine/source-graph.cjs');
const operators={
  '+':(a,b)=>a+b, '-':(a,b)=>a-b, '*':(a,b)=>a*b, '/':(a,b)=>a/b, '%':(a,b)=>a%b, '**':(a,b)=>a**b,
  '<':(a,b)=>a<b, '<=':(a,b)=>a<=b, '>':(a,b)=>a>b, '>=':(a,b)=>a>=b,
  '===':(a,b)=>a===b, '!==':(a,b)=>a!==b
};
const functions=new Set(['abs','floor','ceil','round','trunc','sign','min','max','sin','cos','tan','asin','acos','atan',
  'atan2','hypot','sqrt','cbrt','pow','log','log2','log10','exp','expm1']);
const numeric=s=>typeof s==='string' && /^[+-]?(?:0|[1-9]\d*)(?:\.\d*)?(?:[eE][+-]?\d+)?$|^[+-]?\.\d+(?:[eE][+-]?\d+)?$/.test(s) &&
  Number.isFinite(Number(s));
const raw=(mod,n)=>mod.text.slice(n.start,n.end);

// Build a bounded evaluator from the actual expression tree. Never evaluate
// project text in Node, infer stops from the samples, or rewrite arithmetic.
function inspect({files,entry,location,frame,current,placement,sourceLocation}) {
  if (!frame || location.file!==entry || !/\.m?js$/i.test(entry)) return;
  const index=sourceIndex(files), renderer=index.exported(entry,'frameSVG');
  if (!renderer || renderer.mod.file!==entry || renderer.node.params?.[0]?.type!=='Identifier') return;
  const {mod,node:fn}=renderer;
  const time=mod.lookup(fn.params[0]);
  if (!time || time.written || time.ambiguous) return;
  const {start,end}=location;
  const exprStart=start+raw(mod,location).length-raw(mod,location).trimStart().length;
  const exprEnd=start+raw(mod,location).trimEnd().length;
  const original=mod.at.get(exprStart)?.find(n=>n.end===exprEnd && mod.parents.get(n)?.type==='TemplateLiteral');
  if (!original || original.start<fn.start || original.end>fn.end) return;
  const binding=original.type==='Identifier' && mod.lookup(original);
  // Following a private const is safe only for its single, unchanged use.
  // With multiple users, edits remain at the original consumer.
  const local=binding?.kind==='const' && !binding.written && !binding.ambiguous && binding.uses.length===1 &&
    binding.init && binding.init.start>fn.start && binding.init.end<original.start;
  const root=local?binding.init:original;
  const source=n=>sourceLocation(entry,mod.text,n.start,n.end);
  const global=n=>n?.name==='Math' && !mod.lookup(n);
  const trig=n=>n?.type==='CallExpression' && global(n.callee.object) && ['sin','cos','tan'].includes(fieldName(n.callee));
  const operands=[],seen=new Set();
  let size=0,clock=false,overrides;
  function argument(b) {
    if (!b?.parameter || b.written || b.ambiguous) return;
    const arrow=mod.parents.get(b.id), call=mod.parents.get(arrow);
    if (arrow?.type==='ArrowFunctionExpression' && !arrow.async && arrow.params.length===1 &&
        call?.type==='CallExpression' && call.callee===arrow && !call.optional && call.arguments.length===1)
      return call.arguments[0];
  }
  function label(n) {
    const p=mod.parents.get(n), outer=mod.parents.get(p);
    if (p?.operator==='*') {
      if (trig(p.left) || trig(p.right)) return '振幅';
      const binding=mod.lookup(p.left===n?p.right:p.left);
      if (trig(outer) && (binding===time || argument(binding))) return '角频率';
      return '系数';
    }
    if (p===root && (p.operator==='+' || (p.operator==='-' && p.left===n))) return '基准值';
    if (['<','<=','>','>='].includes(p?.operator)) return '边界';
    return '常量';
  }
  function build(n,owned=true) {
    if (!n || ++size>128) return;
    const unary=n.type==='UnaryExpression' && ['+','-'].includes(n.operator);
    if (n.type==='Literal' && Number.isFinite(n.value) || unary && Number.isFinite(n.argument.value)) {
      const value=unary ? (n.operator==='-'?-n.argument.value:n.argument.value):n.value;
      const id='literal-'+n.start;
      if (owned && numeric(raw(mod,n))) operands.push({id,name:label(n),rawExpression:raw(mod,n),
        evaluatedValue:String(value),editableLiteral:true,sourceLocation:source(n)});
      return ()=>overrides?.[id]??value;
    }
    if (n.type==='Identifier') {
      const b=mod.lookup(n);
      if (b===time) { clock=true; return t=>t; }
      const arg=argument(b);
      if (arg) return build(arg,false);
      if (!b?.init || b.kind!=='const' || b.written || b.ambiguous || b.init.end>n.start || seen.has(b)) return;
      seen.add(b);
      const result=build(b.init,false);
      seen.delete(b);
      return result;
    }
    if (unary) {
      const f=build(n.argument,owned);
      if (f) return n.operator==='-' ? t=>-f(t):t=>+f(t);
    }
    if (n.type==='BinaryExpression' || n.type==='LogicalExpression') {
      const left=build(n.left,owned),right=build(n.right,owned);
      if (!left || !right) return;
      if (n.operator==='&&') return t=>left(t) && right(t);
      if (n.operator==='||') return t=>left(t) || right(t);
      const op=operators[n.operator];
      if (op) return t=>op(left(t),right(t));
    }
    if (n.type==='ConditionalExpression') {
      const condition=build(n.test,owned), yes=build(n.consequent,owned), no=build(n.alternate,owned);
      if (condition && yes && no) return t=>condition(t)?yes(t):no(t);
    }
    if (n.type==='MemberExpression' && global(n.object) && !n.computed && Number.isFinite(Math[fieldName(n)])) {
      const constant=Math[fieldName(n)];
      return ()=>constant;
    }
    if (n.type==='CallExpression' && !n.optional && n.callee.type==='MemberExpression' && !n.callee.computed &&
        global(n.callee.object) && functions.has(fieldName(n.callee))) {
      const f=Math[fieldName(n.callee)], args=n.arguments.map(a=>build(a,owned));
      if (args.every(Boolean)) return t=>f(...args.map(a=>a(t)));
    }
  }
  const evaluate=build(root);
  if (!evaluate || !clock || !Number.isFinite(frame.time)) return;
  const length=frame.duration??index.exported(entry,'duration')?.node.value;
  const a=Math.max(0,placement?.start??0), b=Math.min(length,placement?.end??length);
  if (!Number.isFinite(b) || !(a<b)) return;
  const value=evaluate(frame.time);
  if (!Number.isFinite(value) || !Number.isFinite(Number(current)) ||
      Math.abs(Number(current)-value)>1e-9*Math.max(1,Math.abs(value))) return;
  function sample(values) {
    try {
      overrides=values;
      const value=evaluate(frame.time);
      const samples=Array.from({length:129},(_,i)=>evaluate(a+(b-a)*(i/128)));
      if (!Number.isFinite(value) || !samples.every(Number.isFinite)) return;
      return {start:a,end:b,time:frame.time,value,samples};
    } finally { overrides=undefined; }
  }
  const calculation=sample();
  if (!calculation) return;
  Object.defineProperty(calculation,'preview',{value:values=>{
    if (!values || Array.isArray(values) || typeof values!=='object' ||
        !Object.entries(values).every(([id,v])=>Number.isFinite(v) && operands.some(p=>p.id===id))) return;
    return sample(values);
  }});
  return {expressionText:raw(mod,root),sourceLocation:source(root),confirmedParams:operands,
    calculation,consumer:location,local:!!local};
}

// Use a single numeric range when the whole submitted expression differs
// only at that operand. This is a lossless source edit, never a curve fit.
function operandEdit(descriptor,input) {
  const {file,start,end,replacement}=input, span=descriptor.sourceLocation;
  if (typeof replacement!=='string') return;
  for (const p of descriptor.confirmedParams) {
    const loc=p.sourceLocation;
    let next=replacement;
    if (start===span.start && end===span.end) {
      const prefix=descriptor.expressionText.slice(0,loc.start-start), suffix=descriptor.expressionText.slice(loc.end-start);
      if (!next.startsWith(prefix) || !next.endsWith(suffix)) continue;
      next=next.slice(prefix.length,next.length-suffix.length);
    } else if (loc.start!==start || loc.end!==end) continue;
    if (!numeric(next)) continue;
    if (next===p.rawExpression) return;
    const left=descriptor.expressionText[loc.start-span.start-1];
    const right=descriptor.expressionText.slice(loc.end-span.start);
    if (/^[+-]/.test(next) && (left===next[0] || /^\s*\*\*/.test(right))) next='('+next+')';
    return {file,start:loc.start,end:loc.end,before:p.rawExpression,after:next};
  }
}

module.exports={inspect,operandEdit};
