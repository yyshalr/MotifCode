'use strict';

const {walkScript}=require('./runtime/engine/source-graph.cjs');
const fail=reason=>({ok:false,previewOnly:true,reason});
const nameOf=node=>node?.name ?? node?.value;
const member=node=>node?.type==='MemberExpression' && !node.computed && node.property.name;

function fields(node) {
  if (node?.type!=='ObjectExpression') return;
  const map=new Map();
  for (const p of node.properties) {
    const key=nameOf(p.key);
    if (p.type!=='Property' || p.computed || p.method || p.kind!=='init' ||
        typeof key!=='string' || key==='__proto__' || map.has(key)) return;
    map.set(key,p.value);
  }
  return map;
}

// Moving an object also moves evaluation of its initializer. Restrict the
// movable subtree to inert data, including nested metadata.
function data(node) {
  if (!node) return false;
  if (node.type==='Literal') return node.value===null || ['string','boolean'].includes(typeof node.value) || Number.isFinite(node.value);
  if (node.type==='UnaryExpression' && ['-','+'].includes(node.operator)) return Number.isFinite(node.argument.value);
  if (node.type==='ArrayExpression') return node.elements.every(data);
  const props=fields(node);
  return !!props && [...props.values()].every(data);
}

// Follow the exported value actually consumed by the module runtime. The
// local variable name is irrelevant, including for a named export alias.
function moduleTable(ast) {
  const bindings=new Map(), exports=new Map(), definitions=new Set();
  for (const item of ast.body) {
    if (item.type==='ExportAllDeclaration') return;
    const decl=item.declaration ?? item;
    const exported=item.type==='ExportNamedDeclaration';
    if (decl.type==='VariableDeclaration') {
      for (const d of decl.declarations) if (d.id.type==='Identifier') {
        if (decl.kind==='const') {
          bindings.set(d.id.name,d.init);
          definitions.add(d.id);
        }
        if (exported) exports.set(d.id.name,d.id.name);
      }
    } else if (decl.type==='FunctionDeclaration' && decl.id) {
      bindings.set(decl.id.name,decl);
      if (exported) exports.set(decl.id.name,decl.id.name);
    }
    if (exported) for (const spec of item.specifiers)
      exports.set(nameOf(spec.exported),item.source ? null : nameOf(spec.local));
  }
  const tables=[];
  for (const key of ['cuts','shots','CUTS','SHOTS']) {
    if (exports.has(key)) tables.push({name:exports.get(key)});
  }
  if (exports.has('timeline')) {
    const owner=exports.get('timeline'), props=fields(bindings.get(owner));
    if (!props || [...props].some(([key,v])=>!['cuts','shots'].includes(key) && !data(v))) return;
    for (const field of ['shots','cuts']) {
      const node=props.get(field);
      if (node) tables.push({owner,field,node,name:node.type==='Identifier' ? node.name : null});
    }
  }
  if (tables.length!==1) return;
  const table=tables[0];
  table.aliases=new Set();
  table.array=table.name ? bindings.get(table.name) : table.node;
  if (table.name) table.aliases.add(table.name);
  while (table.array?.type==='Identifier') {
    if (table.aliases.has(table.array.name)) return;
    table.aliases.add(table.array.name);
    definitions.add(table.array);
    table.array=bindings.get(table.array.name);
  }
  if (table.array?.type!=='ArrayExpression') return;
  table.renderer=bindings.get(exports.get('frameSVG'));
  if (exports.has('frameSVG') && !table.renderer) return;
  return {...table,definitions};
}

function timePredicate(fn,method,clock,start,end) {
  const row=fn?.params?.[0]?.name;
  if (!row || row===clock || fn.params.length!==1 || fn.async || fn.generator) return false;
  const body=fn.body.type==='BlockStatement' && fn.body.body.length===1 && fn.body.body[0].type==='ReturnStatement'
    ? fn.body.body[0].argument : fn.body;
  const clauses=body?.type==='LogicalExpression' && body.operator==='&&' ? [body.left,body.right] : [body];
  const bounds=new Set();
  for (const term of clauses) {
    if (term?.type!=='BinaryExpression') return false;
    const forward=term.left.name===clock;
    const bound=forward ? term.right : term.left;
    if ((forward ? term.left : term.right).name!==clock || bound.object?.name!==row) return false;
    if (member(bound)===start && term.operator===(forward ? '>=' : '<=')) bounds.add(start);
    else if (member(bound)===end && term.operator===(forward ? '<' : '>')) bounds.add(end);
    else return false;
  }
  return bounds.has(method==='find' ? end : start);
}

// A table alone cannot establish that a renderer follows it. Prove the
// dispatch and allow local time measured from the selected row. Absolute
// gates, captured clocks, positional reads and writes require a retime plan.
function followsTable(ast,table,start,end) {
  const {renderer:fn,aliases,owner,field}=table;
  const clock=fn?.params?.[0]?.name;
  if (fn && (!clock || fn.async || fn.generator)) return false;
  const parents=new Map(), names=[], uses=[];
  walkScript(ast,(node,parent)=>{
    parents.set(node,parent);
    if (node.type!=='Identifier' || parent?.type==='ExportSpecifier' ||
        table.definitions.has(node) ||
        parent?.type==='MemberExpression' && !parent.computed && parent.property===node ||
        parent?.type==='Property' && !parent.computed && parent.key===node) return;
    if (fn && node.start>=fn.body.start && node.end<=fn.body.end) names.push(node);
    if (node===table.node) return;
    if (aliases.has(node.name)) uses.push(node);
    if (node.name===owner) uses.push(member(parent)===field ? parent : node);
  });
  if (!fn) return !uses.length && ast.body.every(n=>{
    const decl=n.declaration ?? n;
    return decl.type==='ExportNamedDeclaration' && !decl.source ||
      decl.type==='VariableDeclaration' && decl.kind==='const' &&
      decl.declarations.every(d=>data(d.init) || d.id.name===owner || table.definitions.has(d.init));
  });
  if (uses.length!==1) return false;
  const access=parents.get(uses[0]), call=parents.get(access), method=member(access);
  if (!['find','findLast'].includes(method) || call?.type!=='CallExpression' || call.arguments.length!==1 ||
      call.start<fn.body.start || call.end>fn.body.end ||
      !timePredicate(call.arguments[0],method,clock,start,end)) return false;
  for (let p=parents.get(call); p && p!==fn; p=parents.get(p)) {
    if (/Function(?:Declaration|Expression)$/.test(p.type)) return false;
  }
  const decl=parents.get(call);
  const selected=decl?.type==='VariableDeclarator' && parents.get(decl)?.kind==='const' ? decl.id.name : null;
  function reachesReturn(node) {
    let returned=fn.expression===true;
    for (let p=node; p && p!==fn; p=parents.get(p)) {
      if (/Function(?:Declaration|Expression)$/.test(p.type)) return false;
      if (p.type==='ReturnStatement') returned=true;
    }
    return returned;
  }
  let output=false;
  for (const node of names) {
    const parent=parents.get(node);
    if (node.name==='arguments' || node.name==='eval') return false;
    if (node.name===clock && (node.start<call.start || node.end>call.end) &&
        !(selected && parent.type==='BinaryExpression' && parent.operator==='-' && parent.left===node &&
          member(parent.right)===start && parent.right.object.name===selected)) return false;
    if (!selected || node.name!==selected || node===decl.id) continue;
    if (!member(parent)) return false;
    if (member(parent)===start || member(parent)===end) {
      const diff=parents.get(parent);
      if (diff.type!=='BinaryExpression' || diff.operator!=='-' || member(diff.right)!==start ||
          diff.right.object.name!==selected || !(diff.left.name===clock ||
            member(diff.left)===end && diff.left.object.name===selected)) return false;
    }
    let path=parent;
    while (parents.get(path)?.type==='MemberExpression') path=parents.get(path);
    const use=parents.get(path);
    if (use.type==='AssignmentExpression' && use.left===path || use.type==='UpdateExpression' ||
        use.type==='UnaryExpression' && use.operator==='delete' || use.type==='CallExpression' && use.callee===path) return false;
    if (reachesReturn(parent)) output=true;
  }
  return selected ? output : member(decl) && ![start,end].includes(member(decl)) && reachesReturn(call);
}

function planReorderShots({files,entry,shotIds,shots,acorn}) {
  if (!Array.isArray(shotIds) || !Array.isArray(shots) || shots.length<2 || shotIds.length!==shots.length ||
      new Set(shotIds).size!==shots.length || !shotIds.every(id=>typeof id==='string' && id))
    return fail('分镜重排需要当前时间线的完整且无重复的 ID 列表');
  const source=files?.[entry];
  let ast;
  try {
    if (typeof source==='string' && /\.m?js$/i.test(entry)) ast=acorn.parse(source,{sourceType:'module',ecmaVersion:'latest'});
  } catch {}
  const table=ast && moduleTable(ast);
  if (!table || table.array.elements.length!==shots.length) return fail('当前运行时间线没有唯一匹配的模块分镜表');
  const byId=new Map();
  let start,end,position;
  for (const [i,node] of table.array.elements.entries()) {
    const row=fields(node), observed=shots[i];
    if (!row || !data(node)) return fail('分镜含有动态求值或重复字段，不能证明重排不会改变求值结果');
    start ??= row.has('start') ? 'start' : 'startSeconds';
    end ??= row.has('end') ? 'end' : 'endSeconds';
    const id=row.get('id')?.value, from=row.get(start)?.value, to=row.get(end)?.value;
    const title=row.get('label')?.value || row.get('title')?.value, section=row.get('section')?.value;
    if (!id || byId.has(id) || id!==observed?.id || from!==observed.start || to!==observed.end ||
        title && observed.label!=null && observed.label!==(section ? section+' · '+title : title))
      return fail('源码与运行分镜不一致或身份不唯一，请重新加载');
    if (!Number.isFinite(from) || !Number.isFinite(to) || from<0 || from>=to || i && from!==position ||
        row.has('start') && row.has('startSeconds') || row.has('end') && row.has('endSeconds'))
      return fail('分镜必须有明确且连续的起止时间');
    byId.set(id,{node,row,observed});
    position=to;
  }
  if (!shotIds.every(id=>byId.has(id))) return fail('重排序列与当前分镜不匹配');
  if (shotIds.every((id,i)=>id===shots[i].id)) return fail('分镜顺序未变化');
  if (!followsTable(ast,table,start,end)) return fail('无法证明渲染分支和已有动画随分镜移动，请先核实时间作用域');

  // Rewrite only the object slots. This retains separators, comments, trailing
  // commas, quote conventions and all row fields except the two clock tokens.
  const edits=[], reordered=[];
  let cursor=shots[0].start;
  for (const [i,id] of shotIds.entries()) {
    const {node,row,observed}=byId.get(id), slot=table.array.elements[i];
    const length=observed.end-observed.start;
    const next=i===shotIds.length-1 ? position : Number((cursor+length).toPrecision(15));
    if (next<=cursor || Math.abs((next-cursor)-length)>16*Number.EPSILON*Math.max(1,position))
      return fail('重排后无法保持分镜时长');
    let after=source.slice(node.start,node.end);
    const times=[[row.get(start),cursor],[row.get(end),next]];
    for (const [part,value] of times.sort(([a],[b])=>b.start-a.start)) if (part.value!==value)
      after=after.slice(0,part.start-node.start)+value+after.slice(part.end-node.start);
    const before=source.slice(slot.start,slot.end);
    if (before!==after) edits.push({file:entry,start:slot.start,end:slot.end,before,after,movedFrom:node.start});
    reordered.push({...observed,start:cursor,end:next});
    cursor=next;
  }
  return edits.length ? {ok:true,edits,shots:reordered} : fail('分镜顺序未变化');
}

module.exports={planReorderShots};
