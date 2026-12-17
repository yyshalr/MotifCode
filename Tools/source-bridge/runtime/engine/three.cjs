'use strict';

// This adapter only describes construction and consumption sites. It cannot
// grant a write. All accepted JS/HTML and all files for export stay intact.
const {createHash}=require('node:crypto');
const {sourceIndex,walkScript,callable}=require('./source-graph.cjs');
const {embedded,parseMarkup}=require('./source-syntax.cjs');
const cache=new WeakMap();
const hook="globalThis[Symbol.for('motif.scene.three')]";
const keyOf=(...parts)=>createHash('sha256').update(JSON.stringify(parts)).digest('hex');
const supported=/^(?:(?:WebGL|WebGPU)Renderer|Scene|Group|Object3D|Mesh|SkinnedMesh|InstancedMesh|Line|LineSegments|Sprite|Points|(?:Perspective|Orthographic|Array)Camera|(?:Ambient|Directional|Hemisphere|Point|Spot|RectArea)Light|(?:Mesh\w+|Line\w+|Sprite|Points|Shader|RawShader)Material|AnimationMixer|AnimationClip|(?:Vector|Color|Quaternion|Number|Boolean)KeyframeTrack|GLTFLoader|TextureLoader)$/;
const specifier=/(?:^|\/)(?:three(?:\.module)?(?:\.min)?(?:\.m?js)?|GLTFLoader\.m?js)(?:$|[?#])/i;
const locator=(file,source,start,end)=>{
  const before=source.slice(0,start);
  return {file,start,end,line:before.split('\n').length,column:start-before.lastIndexOf('\n')};
};

function fragments(files,visit) {
  for (const [file,source] of Object.entries(files)) {
    if (!/\bnew\s/.test(source) || !/THREE|from\s*['"][^'"]*three|GLTFLoader/i.test(source)) continue;
    if (/\.m?js$/i.test(file)) visit(file,source,0);
    if (/\.html?$/i.test(file)) {
      function script(node) {
        if (node.tagName==='script' && node.sourceCodeLocation && !node.attrs.some(a=>a.name==='src')) {
          const part=embedded(node,source);
          visit(file,part.text,part.start);
        }
        for (const child of node.childNodes??[]) script(child);
      }
      script(parseMarkup(file,source,()=>{}));
    }
  }
}

function imports(mod) {
  const bindings=new Map();
  for (const stmt of mod.ast.body) {
    if (stmt.type!=='ImportDeclaration' || !specifier.test(stmt.source.value)) continue;
    for (const item of stmt.specifiers) bindings.set(item.local,item.imported?.name??'*');
  }
  return bindings;
}

function constructor(mod,table,expr) {
  if (expr?.type!=='NewExpression') return;
  const n=expr.callee;
  if (n.type==='Identifier') return table.get(mod.lookup(n)?.id);
  if (n.type!=='MemberExpression' || n.computed || n.object.type!=='Identifier') return;
  const binding=mod.lookup(n.object);
  if ((binding && table.get(binding.id)==='*') || (!binding && n.object.name==='THREE')) return n.property.name;
}

// Use only the module that actually supplied this constructor. An ES
// namespace binding for a named import shares its module instance.
function namespace(record) {
  const {mod,node,table}=record;
  const callee=node.callee;
  if (callee?.object?.type==='Identifier')
    return {name:callee.object.name,binding:mod.lookup(callee.object)};
  const id=mod.lookup(callee)?.id;
  const declaration=mod.parents.get(mod.parents.get(id));
  if (declaration?.type!=='ImportDeclaration' || declaration.attributes?.length) return;
  const ref=declaration.source;
  for (const [local,role] of table) {
    const item=mod.parents.get(local);
    if (role==='*' && item.type==='ImportNamespaceSpecifier' &&
        mod.parents.get(item).source.value===ref.value) return {name:local.name,binding:mod.lookup(local)};
  }
  let name='sceneModule';
  while (mod.text.includes(name) || mod.lookup(callee,name)) name+='_';
  const start=record.base+declaration.end;
  const after='\nimport * as '+name+' from '+mod.text.slice(ref.start,ref.end)+';\n';
  return {name,specifier:ref.value,edit:{file:record.site.file,start,end:start,before:'',after}};
}

function exported(mod,binding) {
  return [...mod.exports.values()].some(entry=>entry.node &&
    (entry.node===binding.id || mod.lookup(entry.node)===binding));
}

const siteKey=(file,kind,name)=>keyOf('three',file,kind,name);

function seekFunction(mod,node) {
  while (node && !callable(node)) node=mod.parents.get(node);
  if (node?.body.type!=='BlockStatement' || node.params[0]?.type!=='Identifier') return;
  let matches=0;
  walkScript(mod.ast,p=>{
    if (p.type!=='AssignmentExpression' || p.operator!=='=' || p.left.computed ||
        p.left.object?.name!=='window' || mod.lookup(p.left.object) || p.left.property?.name!=='__seek') return;
    if (p.right===node || p.right.type==='Identifier' && mod.lookup(p.right)?.init===node) matches++;
    else matches+=2;
  });
  if (matches!==1) return;
  return {fn:node,time:mod.lookup(node.params[0])};
}

function moduleEvidence(file,source,base,files) {
  if (!/\b(?:Scene|WebGLRenderer|WebGPURenderer|Mesh|AnimationMixer|GLTFLoader|THREE|PerspectiveCamera|OrthographicCamera)\b/.test(source)) return;
  const mod=sourceIndex(base ? {[file]:source} : files).moduleFor(file);
  if (!mod || mod.lookup(mod.ast,'globalThis') || mod.lookup(mod.ast,'Symbol')) return;
  const table=imports(mod), declarations=new Map(), consumers=[], clocks=[], actions=[];
  const location=node=>locator(file,files[file],node.start+base,node.end+base);
  function register(node,id,kind) {
    const binding=mod.lookup(id);
    if (!binding || binding.ambiguous) return;
    const decl=mod.parents.get(mod.parents.get(node));
    const owner=mod.parents.get(decl);
    const independent=decl?.kind==='const' && (owner===mod.ast ||
      owner?.type==='ExportNamedDeclaration' && mod.parents.get(owner)===mod.ast);
    const name=id.name;
    const site={...location(node),name,kind,independent};
    const info={key:siteKey(file,kind,name),mod,node,binding,site,base,table,location,exported:exported(mod,binding)};
    declarations.set(binding,info);
  }
  walkScript(mod.ast,n=>{
    if (n.type!=='VariableDeclarator' || n.id.type!=='Identifier') return;
    const kind=constructor(mod,table,n.init);
    if (kind && supported.test(kind)) register(n.init,n.id,kind);
    if (n.init?.type==='AwaitExpression') {
      const target=n.init.argument?.callee;
      if (!target || target.computed || target.property?.name!=='loadAsync') return;
      const type=declarations.get(mod.lookup(target.object))?.site.kind ?? constructor(mod,table,target.object);
      if (['GLTFLoader','TextureLoader'].includes(type)) register(n.init,n.id,type==='GLTFLoader'?'GLTF':'Texture');
    }
  });
  for (const record of declarations.values()) {
    const role=record.site.kind;
    if (!['WebGLRenderer','WebGPURenderer','AnimationMixer'].includes(role)) continue;
    for (const ref of record.binding.uses) {
      const member=mod.parents.get(ref);
      if (member?.type!=='MemberExpression' || member.computed || member.optional) continue;
      const method=member.property.name, call=mod.parents.get(member);
      if (call?.type!=='CallExpression' || call.optional || call.callee!==member ||
          call.arguments.some(arg=>arg.type==='SpreadElement') || mod.lookup(call,'globalThis') || mod.lookup(call,'Symbol')) continue;
      if (method==='render' && role!=='AnimationMixer' && call.arguments.length===2)
        consumers.push({record,call,member,ref,site:location(call)});
      if (role==='AnimationMixer' && method==='clipAction') actions.push({record,call});
      if (role==='AnimationMixer' && ['update','setTime'].includes(method) && call.arguments.length===1)
        clocks.push({record,call,member,ref,method,site:location(call)});
    }
  }
  return {file,mod,base,declarations,consumers,clocks,actions,location,table};
}

function build(files) {
  const modules=[],records=new Map(),sites={},patched={},mutations=new Map();
  fragments(files,(file,text,base)=>{
    const mod=moduleEvidence(file,text,base,files);
    if (mod) modules.push(mod);
  });
  if (!modules.some(m=>m.consumers.length)) return;
  function edit(file,start,end,after) {
    if (!mutations.has(file)) mutations.set(file,[]);
    mutations.get(file).push({start,end,after});
  }
  const resolved=new Map();
  // A named import has no namespace value to pass through. An additional
  // binding for the *same ES module record* in the observation copy avoids
  // importing a second version or evaluating another copy of the module.
  function library(r) {
    if (!['Scene','WebGLRenderer'].includes(r.site.kind)) return;
    const ref=namespace(r);
    if (!ref?.edit) return ref?.name;
    if (!resolved.has(r.mod)) resolved.set(r.mod,new Map());
    const table=resolved.get(r.mod);
    if (!table.has(ref.specifier)) {
      let alias=ref.name;
      while (r.mod.text.includes(alias) || [...table.values()].includes(alias)) alias+='_';
      const {file,start,end,after}=ref.edit;
      edit(file,start,end,after.replace('as '+ref.name+' from','as '+alias+' from'));
      table.set(ref.specifier,alias);
    }
    return table.get(ref.specifier);
  }
  const all=modules.flatMap(m=>[...m.declarations.values()]);
  const duplicates=new Set(),seen=new Set();
  for (const r of all) {
    if (seen.has(r.key)) duplicates.add(r.key);
    seen.add(r.key);
  }
  for (const r of all) {
    const {site}=r;
    if (duplicates.has(r.key)) {
      r.key=keyOf(r.key,site.start);
      site.independent=false;
    }
    if (r.mod.lookup(r.node,'globalThis') || r.mod.lookup(r.node,'Symbol')) continue;
    records.set(r.key,r);
    sites[r.key]=site;
    edit(site.file,site.start,site.start,hook+".mark('"+r.key+"',");
    const namespace=library(r);
    edit(site.file,site.end,site.end,namespace?','+namespace+')':r.site.kind==='GLTF'?',undefined,true)':')');
  }
  for (const m of modules) {
    for (const {record,call} of m.actions) {
      if (!records.has(record.key)) continue;
      edit(m.file,call.start+m.base,call.start+m.base,hook+'.action(');
      edit(m.file,call.end+m.base,call.end+m.base,')');
    }
    for (const {record,call,member,ref,site,method} of [...m.consumers,...m.clocks]) {
      if (!records.has(record.key)) continue;
      const inputs=method ? [] : call.arguments.map(n=>n.type==='Identifier'?m.declarations.get(m.mod.lookup(n))?.key:null);
      let key=keyOf(record.key,method??'render',inputs);
      const repeated=!!sites[key];
      if (repeated) {
        sites[key].independent=false;
        key=keyOf(key,site.start);
      }
      sites[key]={...site,kind:method??'render',name:record.site.name,independent:!repeated && record.site.independent};
      const prefix=method?'clock('+JSON.stringify(method)+',':'present(';
      // Preserve argument evaluation count. Never repeat a factory or
      // dispatch an extra render to find the active camera.
      const open=m.mod.text.indexOf('(',member.end);
      if (!/^\s*$/.test(m.mod.text.slice(member.end,open))) continue;
      edit(m.file,call.start+m.base,open+1+m.base,hook+'.'+prefix+JSON.stringify(key)+','+ref.name+',');
    }
  }
  for (const [file,changes] of mutations) {
    let text=files[file];
    for (const {start,end,after} of changes.sort((a,b)=>b.start-a.start)) text=text.slice(0,start)+after+text.slice(end);
    patched[file]=text;
  }
  return {modules,records,program:{sites,files:patched}};
}

function threeEvidence(files) {
  if (!cache.has(files)) {
    // A plugin miss or unsupported syntax must never break clean playback.
    let found;
    try { found=build(files); } catch { found=undefined; }
    cache.set(files,found);
  }
  return cache.get(files);
}

module.exports={siteKey,seekFunction,exported,constructor,namespace,threeEvidence,threeProgram:files=>threeEvidence(files)?.program};
