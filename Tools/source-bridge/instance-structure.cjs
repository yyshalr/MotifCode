'use strict';

const {singleReturn}=require('./source-proof.cjs');

const layer=require('./layer-ops.cjs');
const {planHTMLStructure}=require('./html-ops.cjs');
const {buildVectorMarkup}=require('./vector-ops.cjs');
const {wrapsFragment,clockEdits}=require('./source-translator.cjs');
const {evidence}=require('./frame-evidence.cjs');
const {walkScript}=require('./runtime/engine/source-graph.cjs');
const {parseMarkup}=require('./runtime/engine/source-syntax.cjs');
const {localReference}=require('./runtime/engine/source-scope.cjs');

function unbound(reason) {
  throw Object.assign(Error(reason),{code:'UNBOUND_STRUCTURE'});
}

// A traced call shows this frame's target. A shadowed or reassigned callee
// could return another definition in the next frame at the same site.
function fixedProducer(ctx,hint) {
  const use=hint.calls[0];
  const call=use.reference ? ctx.origins[use.producerIndex] : use;
  if (!call?.direct || call.file!==ctx.entry) return false;
  const contains=(pattern,name)=>{
    let hit=false;
    walkScript(pattern,n=>{if (n.type==='Identifier' && n.name===name) hit=true;});
    return hit;
  };
  if (ctx.renderer.params.some(p=>contains(p,call.callee)) ||
      !layer.clockIsStable(ctx.renderer,call.callee)) return false;
  let name=call.callee;
  if (hint.file!==ctx.entry) {
    const imported=ctx.parse(ctx.entry).body.find(n=>n.type==='ImportDeclaration' &&
      localReference(ctx.entry,n.source.value)===hint.file && n.specifiers.some(s=>s.local.name===name));
    const spec=imported?.specifiers.find(s=>s.local.name===name);
    if (!spec) return false;
    name=spec.imported?.name ?? 'default';
  }
  const ast=ctx.parse(hint.file);
  for (const statement of ast.body) {
    const decl=statement.declaration ?? statement;
    const direct=decl.type==='FunctionDeclaration' && decl.id?.name===name ? decl :
      decl.kind==='const' ? decl.declarations.find(d=>d.id.name===name)?.init :
      statement.type==='ExportDefaultDeclaration' && name==='default' ? decl : null;
    if (!direct || direct.start!==hint.origin.fnStart) continue;
    if (decl.kind==='const' || !direct.id) return true;
    let mutable=false;
    walkScript(ast,n=>{
      const target=n.type==='AssignmentExpression' || n.type==='ForInStatement' || n.type==='ForOfStatement'
        ? n.left : n.type==='UpdateExpression' ? n.argument : null;
      if (target && contains(target,direct.id.name)) mutable=true;
    });
    return !mutable;
  }
  return false;
}

// A return edge for one tag does not prove that the tag owns the whole
// result. e.g. both nodes in "<g><path/></g>" can share the same call site.
function returnedRoot(ast,source,hint) {
  const {origin}=hint;
  const route=layer.syntaxAt(ast,origin.start);
  const literal=route.find(n=>n.start===origin.literalStart && n.end===origin.literalEnd);
  const fn=route.find(n=>n.start===origin.fnStart && /Function(?:Declaration|Expression)$/.test(n.type));
  if (!fn || !literal || fn.generator || fn.async || source.slice(literal.start+1,origin.start).trim()) return false;
  if (singleReturn(fn)!==literal) return false;
  // Parse the author's actual element skeleton once. An arbitrary string
  // interpolation in child position could inject additional root siblings.
  const token='\uE000';
  const markup=literal.quasis?.map(q=>q.value.cooked).join(token) ?? literal.value;
  if (typeof markup!=='string') return false;
  try {
    const {childNodes}=parseMarkup('fragment.svg',markup,()=>{throw Error();});
    const root=childNodes[0];
    if (childNodes.length!==1 || root.tagName!==(origin.convertedFrom??origin.tag) ||
        markup.slice(root.sourceCodeLocation.endOffset).trim()) return false;
    let attributes=0;
    function count(node) {
      for (const attr of node.attrs) attributes+=attr.value.split(token).length-1;
      node.childNodes.forEach(count);
    }
    count(root);
    return attributes===(literal.expressions?.length??0) && root;
  } catch { return false; }
}

function anonymousGraphics(node) {
  return /^(g|circle|rect|ellipse|line|path|polyline|polygon|text)$/.test(node.tagName) &&
    node.attrs.every(a=>!/^on|^(id|data-(layer|group|motif-id|motion-id|track|character|camera))$/i.test(a.name)) &&
    node.childNodes.every(anonymousGraphics);
}

function pathOf(node) {
  const path=node?.elementPath;
  return path?.length && path.every(i=>Number.isSafeInteger(i) && i>=0) ? path : null;
}

function siblings(nodes) {
  const paths=nodes.map(pathOf);
  const first=paths[0];
  return first && paths.every(p=>p?.length===first.length && first.slice(0,-1).every((v,i)=>p[i]===v));
}

function neighbours(session,params) {
  const {node}=params.evidence;
  if (params.targetParentId || !pathOf(node)) unbound('无法证明当前父级中的同级位置');
  const nodes=[...session.frame.byId.values()].filter(n=>n?.runtime && siblings([node,n]))
    .sort((a,b)=>a.elementPath.at(-1)-b.elementPath.at(-1));
  const index=nodes.indexOf(node);
  const to=Number.isSafeInteger(params.targetIndex) ? params.targetIndex :
    params.direction==='up' ? index+1 : params.direction==='down' ? index-1 : -1;
  if (index<0 || to<0 || to>=nodes.length || to===index) return null;
  const first=Math.min(index,to);
  const peers=nodes.slice(first,Math.max(index,to)+1).map(n=>evidence(session,{},n.id));
  return {peers,from:index-first,to:to-first};
}

// After a previous grouping or sort the call is still evaluated at its old
// argument position. The rendered slot is the single reference in the live
// arm of the immediately invoked arrow, not the evaluation position.
function outputReference(parent,argument,time) {
  const fn=parent?.callee;
  if (fn?.type!=='ArrowFunctionExpression' || fn.async || !fn.expression ||
      fn.params.length!==parent.arguments.length || !fn.params.every(p=>p.type==='Identifier') ||
      fn.body.type!=='ConditionalExpression') return;
  const parameter=fn.params[parent.arguments.indexOf(argument)];
  if (!parameter || parameter===fn.params.at(-1)) return;
  const condition=fn.body.test;
  const enabled=fn.params.at(-1).name;
  if (condition.name!==enabled) {
    // A group is absent if all its members disappeared. The selected,
    // observed argument proves that this group has at least one member.
    const includes=expr=>expr.name===parameter.name ||
      expr.operator==='||' && (includes(expr.left) || includes(expr.right));
    if (condition.operator!=='&&' || condition.left.name!==enabled || !includes(condition.right)) return;
  }
  const test=parent.arguments.at(-1);
  let active;
  if (typeof test.value==='boolean') active=test.value;
  else if (test.callee?.name==='__svgEditSample' && test.arguments[0]?.value===null &&
      Number.isFinite(test.arguments[1]?.value) && Number.isFinite(test.arguments[2]?.value))
    active=time>=test.arguments[1].value && time<test.arguments[2].value;
  else return;
  const uses=[];
  walkScript(active?fn.body.consequent:fn.body.alternate,node=>{
    if (/Function(?:Declaration|Expression)$/.test(node.type) && node.params.some(p=>p.name===parameter.name)) return false;
    if (node.type==='Identifier' && node.name===parameter.name) uses.push(node);
  });
  return uses.length===1 ? uses[0] : undefined;
}

function unit(ctx,ev) {
  const {entry,source,parse,renderer}=ctx;
  const {binding:b,hint,node}=ev;
  if (b?.kind!=='instance' || b.file!==entry || b.localTag || b.iterationIndex!=null ||
      hint?.calls?.length!==1 || hint.memberCount>1 || hint.origin.inLoop || hint.calls[0].inLoop ||
      hint.calls[0].kind!=='call' || hint.calls[0].start!==b.start || hint.calls[0].end!==b.end)
    unbound('无法证明该对象是当前调用结果的独立根元素');
  const root=returnedRoot(parse(hint.file),ev.files[hint.file],hint);
  if (!root || !fixedProducer(ctx,hint)) unbound('无法证明当前调用始终返回所选的独立根元素');
  let route=layer.syntaxAt(parse(entry),b.start);
  const type=hint.calls[0].reference ? 'Identifier' : 'CallExpression';
  let i=route.findIndex(n=>n.type===type && n.start===b.start && n.end===b.end);
  if (i<0 || !layer.inRenderExpression(route.slice(0,i),renderer))
    unbound('不能把结构修改写入共享函数或循环体');
  const pos=pathOf(node);
  for (const other of ctx.frame.byId.values()) {
    if (!other || other===node || !other.hint?.calls.some(c=>c.file===entry && c.start===b.start && c.end===b.end)) continue;
    const child=pathOf(other);
    if (!pos || !child || child.length<=pos.length || !pos.every((v,j)=>v===child[j]))
      unbound('同一调用还产生了其他独立对象');
  }
  // Include previous instance-local geometry, motion and child edits.
  for (;;) {
    const parent=route[i-1];
    if (parent?.arguments?.[0]===route[i] && (wrapsFragment(parent,source) ||
        source.slice(parent.callee.start,parent.callee.end)===layer.appendChild.toString())) {
      i--;
      continue;
    }
    const slot=outputReference(parent,route[i],ctx.frame.time);
    if (!slot) break;
    route=layer.syntaxAt(parse(entry),slot.start);
    i=route.indexOf(slot);
  }
  const expression=route[i], parent=route[i-1];
  // Merging "object + f() + g()" could move object.valueOf() past g().
  const delayedCoercion=parent?.operator==='+' && parent.right===expression &&
    !['Literal','TemplateLiteral','BinaryExpression'].includes(parent.left.type);
  for (;i>0 && route[i]!==renderer;i--) {
    const p=route[i-1], n=route[i];
    if (p===renderer && renderer.body===n || p.type==='ReturnStatement') break;
    if (p.type==='ArrowFunctionExpression' && p.expression && route[i-2]?.callee===p) {
      i--;
      continue;
    }
    if (p.type==='TemplateLiteral' && p.expressions.includes(n) ||
        p.type==='BinaryExpression' && p.operator==='+' ||
        p.type==='ConditionalExpression' && p.test!==n) continue;
    unbound('调用结果还参与其他运算，不能单独改变它的结构');
  }
  return {expression,ev,root,delayedCoercion};
}

function paintOrder(session,method,params) {
  const targets=[...params.structureTargets.values()];
  const selected=targets.map(e=>e.node);
  if (!['layer.reorder','layer.group','layer.ungroup'].includes(method) ||
      !selected.length || selected.some(n=>!pathOf(n))) return;
  const nodes=[...session.frame.byId.values()].filter(n=>n && pathOf(n));
  const refusal=reason=>({ok:false,reason});
  if (targets.some(t=>t.references?.unknown || t.references?.edges?.length))
    return refusal('该结构有共享引用，无法把合成变化限定在选中实例');
  if (method==='layer.ungroup') return;
  if (params.targetParentId) {
    const [child,parent]=selected;
    if (!parent || parent.tag!=='g' || child.namespaceURI!==parent.namespaceURI ||
        !child.svgParentMatrix || JSON.stringify(child.svgParentMatrix)!==JSON.stringify(parent.svgWorldMatrix))
      return refusal('换父级无法保持当前坐标变换');
    const chain=n=>nodes.filter(p=>p.elementPath.length<n.elementPath.length &&
      p.elementPath.every((v,i)=>v===n.elementPath[i]));
    const before=chain(child),after=[...chain(parent),parent];
    const changesComposition=n=>{
      const s=n.computedStyles??{};
      return ['mask','mask-image','clip-path','filter','mix-blend-mode','isolation','opacity','transform'].some(key=>{
        const value=s[key]??n.svgAttrs?.[key];
        return value && !['none','normal','auto','1'].includes(value);
      }) || n.runtimeAnimations?.length || n.runtimeSMIL?.length;
    };
    if ([...before,...after].some(n=>(!before.includes(n) || !after.includes(n)) && changesComposition(n)))
      return refusal('目标父级与原层级有不同的遮罩、变换、混合、透明度或动画');
    return;
  }
  const group=nodes.filter(n=>siblings([n,selected[0]])).sort((a,b)=>a.elementPath.at(-1)-b.elementPath.at(-1));
  if (method==='layer.group') {
    const indices=selected.map(n=>group.indexOf(n));
    if (indices.includes(-1) || Math.max(...indices)-Math.min(...indices)+1!==indices.length)
      return refusal('只能将相邻同级对象编组，以保持未选图层的合成顺序');
    return;
  }
  const from=group.indexOf(selected[0]);
  const to=params.targetIndex??(params.direction==='up'?from+1:params.direction==='down'?from-1:-1);
  if (!Number.isInteger(to) || to<0 || from<0 || to>=group.length || from===to)
    return refusal('没有可移动到的同级绘制位置');
  const participants=group.slice(Math.min(from,to),Math.max(from,to)+1);
  if (participants.some(n=>!n.runtime || n.locked)) return refusal('换序范围包含未绑定或锁定的图层');
  const levels=participants.map(n=>{
    const s=n.computedStyles??{};
    const html=!!n.hint?.origin?.html;
    const fixed=html && s.position!=null && s.position!=='static';
    return JSON.stringify([n.namespaceURI,s['z-index']??'auto',s.order??'0',fixed,s.float??'none']);
  });
  if (new Set(levels).size!==1) return refusal('CSS 层叠、布局顺序或命名空间不同，交换源码不能证明绘制顺序改变');
  return {ok:true,runtimeIds:participants.map(n=>n.id),order:{path:selected[0].elementPath,destination:group[to].elementPath}};
}

function planInstanceStructure(session,method,params) {
  let selected=[...params.structureTargets.values()];
  if (selected.some(ev=>ev.html)) return planHTMLStructure(session,method,params);
  const literal=ev=>ev.binding?.kind==='tag' && !(ev.node.origin?.memberCount>1);
  if (selected.every(literal)) return null;
  if (selected.some(ev=>!ev.binding)) unbound('该结构操作缺少可独立修改的源码范围');
  if (!['layer.delete','layer.duplicate','layer.reorder','layer.group','layer.create','vector.createShape'].includes(method))
    unbound('该结构操作缺少可独立修改的源码范围');
  let movement;
  if (method==='layer.reorder') {
    movement=neighbours(session,params);
    if (!movement) return {ok:false,reason:'没有可移动到的同级位置'};
    selected=movement.peers;
  }
  const {files,entry}=selected[0];
  const source=files[entry], frame=session.frame, asts=new Map();
  const parse=file=>{
    if (!asts.has(file)) asts.set(file,layer.parseModuleSource(files[file]));
    return asts.get(file);
  };
  const renderer=layer.declaredRenderFunction(parse(entry));
  if (!renderer) unbound('未找到同步的渲染函数');
  const units=selected.map(ev=>unit({entry,source,parse,renderer,frame,origins:session.originTable},ev));
  const edits=[];
  const edit=(start,end,after)=>edits.push({file:entry,start,end,before:source.slice(start,end),after});
  const gate=selected[0].binding.window;
  let active='true';
  if (frame.scope?.kind==='window') {
    if (!gate || selected.some(ev=>ev.binding.window!==gate || !ev.binding.canAnimate) ||
        !clockEdits(files,entry,entry,edits)) unbound('无法确认所选时间范围的作用时间');
    active='__svgEditSample(null,'+gate.start+','+gate.end+')';
  }
  if (method==='layer.delete') {
    for (const {expression:{start,end}} of units) {
      edit(start,start,'((value,active)=>active?"":value)(');
      edit(end,end,', '+active+')');
    }
    return {ok:true,edits};
  }
  if (method==='layer.duplicate') {
    for (const {expression,ev,root} of units) {
      if (expression.type!=='CallExpression' || expression.start!==ev.binding.start ||
          expression.end!==ev.binding.end || !anonymousGraphics(root))
        unbound('复制需要独立的匿名图形调用，不能共享已有的标识或编辑表达式');
      edit(expression.start,expression.start,'((fragment,enabled)=>`${fragment}${enabled?fragment:""}`)(');
      edit(expression.end,expression.end,', '+active+')');
    }
    return {ok:true,edits};
  }
  if (method==='layer.create' || method==='vector.createShape') {
    if (units.length!==1 || selected[0].node.tag!=='g') unbound('需要独立的分组调用才能插入子节点');
    const {start,end}=units[0].expression;
    const make=method==='layer.create' ? layer.buildLayerMarkup : buildVectorMarkup;
    const built=make(params,{indent:''});
    if (!built.ok) return built;
    if (params.attributes?.id!=null && params.attributes.id!==built.layerId ||
        [...frame.byId.values()].some(n=>n?.domId===built.layerId))
      return {ok:false,reason:'新图形的 ID 无效或已被使用'};
    edit(start,start,'('+layer.appendChild.toString()+')(');
    edit(end,end,', `'+layer.encodeMarkup(built.markup.trim(),'`')+'`, '+active+')');
    return {ok:true,edits,layerId:built.layerId};
  }
  return compose(units,source,active,edit,edits,params,movement,frame);
}

// Change only the separators between call expressions. Keep the calls and
// their arguments in place and in order, including identical sibling calls.
function compose(units,source,active,edit,edits,params,movement,frame) {
  if (!siblings(units.map(u=>u.ev.node))) unbound('无法确认所选调用的同一父级');
  units.sort((a,b)=>a.ev.node.elementPath.at(-1)-b.ev.node.elementPath.at(-1));
  if (units.length>1 && units[0].delayedCoercion) unbound('不能改变相邻表达式的隐式类型转换顺序');
  const slots=units.map(u=>u.expression);
  for (let i=1;i<slots.length;i++) {
    const from=slots[i-1].end, to=slots[i].start;
    if (from>=to || !/^\s*(?:\+|}\$\{)\s*$/.test(source.slice(from,to)) ||
        units[i].ev.node.elementPath.at(-1)!==units[i-1].ev.node.elementPath.at(-1)+1)
      unbound('只能组合连续且相互独立的返回值');
    edit(from,to,', ');
  }
  const names=slots.map((_,i)=>'piece'+i);
  const original=names.map(n=>'$'+'{'+n+'}').join('');
  let content;
  let test='active';
  if (movement) {
    const order=[...names];
    order.splice(movement.to,0,...order.splice(movement.from,1));
    content=order.map(n=>'$'+'{'+n+'}').join('');
  } else {
    const id=String(params.groupId || 'group-'+Date.now()).replace(/[^a-zA-Z0-9_-]/g,'-');
    if ([...frame.byId.values()].some(n=>n?.domId===id)) return {ok:false,reason:'编组 ID 已被使用'};
    const label=params.groupLabel ? ' data-label="'+layer.escapeAttr(params.groupLabel)+'"' : '';
    test+=' && ('+names.join(' || ')+')';
    content=layer.encodeMarkup('<g id="'+id+'"'+label+'>','`')+original+'</g>';
  }
  edit(slots[0].start,slots[0].start,'(('+names.join(', ')+', active)=>'+test+' ? `'+content+'` : `'+original+'`)(');
  edit(slots.at(-1).end,slots.at(-1).end,', '+active+')');
  return {ok:true,edits};
}

module.exports={planInstanceStructure,paintOrder};
