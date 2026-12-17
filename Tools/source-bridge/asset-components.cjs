'use strict';

const path=require('node:path').posix;
const {sourceIndex,walkScript,callable}=require('./runtime/engine/source-graph.cjs');
const {pureFunction,pure,result}=require('./placement-source.cjs');
const {resolveInsertionPoint,insertionEdits}=require('./layer-ops.cjs');
const {planImportSVG}=require('./vector-ops.cjs');

const check=(ok,reason)=>{if (!ok) throw Error(reason);};
const attr=v=>String(v).replaceAll('&','&amp;').replaceAll('"','&quot;').replaceAll('<','&lt;').replaceAll('>','&gt;');
const relative=(file,target)=>{
  const ref=path.relative(path.dirname(file),target).split('/').map(encodeURIComponent).join('/');
  return ref.startsWith('../')?ref:'./'+ref;
};
const pageOf=entry=>/\.m?js$/i.test(entry)?'index.html':entry;

function moduleSafe(index,mod,pathSet=new Set()) {
  if (!mod || pathSet.has(mod) || pathSet.size>48) return false;
  const seen=new Set(pathSet).add(mod);
  return mod.ast.body.every(stmt=>{
    if (stmt.directive || stmt.type==='EmptyStatement') return true;
    if (stmt.source) {
      if (!/^\.\.?\//.test(stmt.source.value)) return false;
      return moduleSafe(index,index.moduleFor(path.join(path.dirname(mod.file),stmt.source.value)),seen);
    }
    const decl=stmt.declaration??stmt;
    if (callable(decl) || stmt.type==='ExportNamedDeclaration' && !stmt.declaration) return true;
    return decl.kind==='const' && decl.declarations.every(d=>d.id.type==='Identifier' && (callable(d.init) || pure(mod,d.init,index)));
  });
}

// Offer actual, callable markup producers. This is a source proof, never a
// probe invocation. Importing a new module must not run initialization code.
function definitions(index,file,entry) {
  const mod=index.moduleFor(file);
  if (!mod || file!==entry && !moduleSafe(index,mod)) return [];
  const items=[];
  for (const name of mod.exports.keys()) {
    if (!/^[\w$]+$/.test(name) || name==='frameSVG' && file===entry) continue;
    const target=index.exported(file,name);
    if (!target || !pureFunction(target.mod,target.node,index)) continue;
    const {node}=target;
    const body=result(node);
    const src=target.mod.text.slice(body.start,body.end);
    if (!/<(?:svg|g|text|circle|ellipse|path|polygon|polyline|line|rect|image|use|foreignObject)\b/.test(src)) continue;
    if (/<(?:script|iframe)\b|\son\w+\s*=/i.test(src)) continue;
    if (file===entry && !node.id && !mod.exports.get(name).node?.name) continue;
    items.push({name,target,parameters:node.params.slice(1).map(p=>p.name),firstParameter:node.params[0]?.name});
  }
  return items;
}

function scalarLiteral(value) {
  check(Number.isFinite(value) && Math.abs(value)<=1e6 || typeof value==='boolean' ||
    typeof value==='string' && /^[\p{L}\p{N} .,%#()_:+-]{0,256}$/u.test(value),'组件需要有限数值、布尔值或普通文本参数');
  return JSON.stringify(value);
}

function generator({entry,files,definition,args=[],bindTime=true},file,loc,time,group) {
  const index=sourceIndex(files);
  const defs=definitions(index,file,entry);
  const chosen=definition!=null ? defs.find(d=>d.name===definition) : defs.length===1?defs[0]:null;
  check(chosen,'请选择一个能验证的 SVG 源码组件，不能推断动态调用或执行有副作用的工厂');
  check(typeof bindTime==='boolean','请确认是否将组件第一个参数绑定时间');
  const names=bindTime?chosen.parameters:chosen.target.node.params.map(p=>p.name);
  check(Array.isArray(args) && names.length===args.length,'请提供组件参数 '+names.join(', '));
  const edits=[],mod=index.moduleFor(entry),src=mod.text;
  const statements=mod.ast.body, {name,target}=chosen;
  const site=[...mod.at.values()].flat().filter(n=>n.start<=loc.insertAt && n.end>loc.insertAt).at(-1);
  let alias;
  if (file===entry) {
    alias=target.node.id?.name??mod.exports.get(name).node.name;
    const fn=mod.lookup(site,alias);
    check(fn?.init===target.node,'入口处的同名函数不是所选定义');
  } else {
    for (const stmt of statements) if (stmt.type==='ImportDeclaration') {
      for (const s of stmt.specifiers) {
        const b=mod.lookup(site,s.local.name);
        if (b?.from===file && b.imported===name && b.id===s.local) alias=s.local.name;
      }
    }
    if (!alias) {
      const identifiers=new Set();
      walkScript(mod.ast,n=>{if (n.type==='Identifier') identifiers.add(n.name);});
      alias=name==='default'?'fragment':name;
      while (identifiers.has(alias)) alias+='_';
      const parts=name==='default'?alias:'{'+name+(alias===name?'':' as '+alias)+'}';
      const at=statements.find(n=>!n.directive)?.start??0;
      edits.push({file:entry,start:at,end:at,before:'',after:'import '+parts+' from '+JSON.stringify(relative(entry,file))+';\n'});
    }
  }
  const values=args.map(scalarLiteral);
  if (bindTime && chosen.firstParameter) values.unshift(time);
  return {edits,operand:'`'+group+'${'+alias+'('+values.join(', ')+')}</g>`'};
}

function mediaMarkup(kind,id,box,href,time,volume) {
  check(Number.isFinite(volume)&&volume>=0&&volume<=1,'音量必须为 0 至 1');
  // The fragment is an actual media URL with an explicit source clock.
  // Native browsers seek it when constructing the element. The same expression
  // is observed for deterministic scrubbing and offline audio mixing.
  const wrap=kind==='video'?'<div xmlns="http://www.w3.org/1999/xhtml" style="width:100%;height:100%">':'';
  return '`<foreignObject id="'+id+'" '+box+'>'+wrap+'<'+kind+' xmlns="http://www.w3.org/1999/xhtml" '+
    'src="'+attr(href)+'#t=${'+time+'}" preload="auto" playsinline="" '+
    'onloadedmetadata="this.volume='+volume+'" style="width:100%;height:100%"></'+kind+'>'+(wrap?'</div>':'')+'</foreignObject>`';
}

function place(context,staged,kind) {
  const {layerId:id,entry,start,end,offset=0,rate=1,volume=1,x=0,y=0,width=320,height=180}=context;
  const file=staged.assetPath;
  const files={...context.files,...staged.sources};
  const href=relative(pageOf(entry),file);
  const requested=context.sourceHint?.window;
  check(typeof id==='string' && /^[a-zA-Z_][\w.-]*$/.test(id),'需要一个独立图层 ID');
  const pattern=new RegExp('\\bid\\s*=\\s*[\\x22\\x27]'+id.replaceAll('.','\\.')+'[\\x22\\x27]');
  check(!Object.values(files).some(text=>pattern.test(text)),'作品已有该 ID 的图层');
  check([start,end,offset,rate,x,y,width,height].every(Number.isFinite) && start>=0 && end>start &&
    width>0 && height>0 && (!context.frame || Number.isFinite(context.frame.duration) && end<=context.frame.duration) &&
    (!requested || start>=requested.start && end<=requested.end),'素材的位置、大小或时间超出所选范围');
  const window={start,end};
  const opts={...context,files,sourceHint:{...context.sourceHint,window}};
  const loc=resolveInsertionPoint(opts);
  if (!loc.ok) return loc;
  const box='x="'+x+'" y="'+y+'" width="'+width+'" height="'+height+'"';
  const group='<g id="'+id+'" transform="translate('+x+' '+y+')">';
  const time='('+loc.clock+' - '+start+') * '+rate+' + '+offset;
  let markup='', operand, edits=[];
  if (kind==='script') {
    const component=generator(opts,file,loc,time,group);
    edits=component.edits;
    operand=component.operand;
  } else if (kind==='svg' && opts.markup) {
    const vector=planImportSVG(opts);
    if (!vector.ok) return vector;
    edits=vector.edits;
  } else if (kind==='image' || kind==='svg') {
    markup='<image id="'+id+'" '+box+' href="'+attr(href)+'"/>';
  } else if (kind==='audio' || kind==='video') {
    check(offset>=0 && offset+(end-start)*rate>=0,'媒体取源时间不能为负数');
    operand=mediaMarkup(kind,id,box,href,time,volume);
  } else if (kind==='html' || kind==='style') {
    const source=kind==='html'?'src="'+attr(href)+'"':'srcdoc="'+attr('<!doctype html><link rel="stylesheet" href="'+href+'"><body></body>')+'"';
    markup='<foreignObject id="'+id+'" '+box+'><iframe xmlns="http://www.w3.org/1999/xhtml" sandbox="" '+
      source+' style="display:block;width:100%;height:100%;border:0"></iframe></foreignObject>';
  } else return {ok:false,reason:'模型需要具备加载来源的三维场景'};
  if (markup || operand) edits.push(...insertionEdits(loc,markup,operand));
  return {ok:true,...staged,layerId:id,edits,label:'摆放素材',response:{assetPath:file,placementWindow:window}};
}

module.exports={place,definitions,relative,pageOf,scalarLiteral};
