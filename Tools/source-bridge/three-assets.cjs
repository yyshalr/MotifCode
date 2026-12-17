'use strict';

const {siteKey,seekFunction,threeEvidence,namespace}=require('./runtime/engine/three.cjs');
const {sourceScope,localReference}=require('./runtime/engine/source-scope.cjs');
const {walkScript}=require('./runtime/engine/source-graph.cjs');
const acorn=require('./runtime/node_modules/acorn');
const {source}=require('./three-edits.cjs');
const {materialize,kindOf}=require('./asset-library.cjs');
const {relative,pageOf}=require('./asset-components.cjs');
const check=(ok,reason)=>{if (!ok) throw Error(reason);};

// Reuse a loader constructor imported by the project. Never install a
// dependency, call the author's factory, or reuse a possibly configured
// loader (its path or manager may give the URL another meaning).
function gltfLoader(module) {
  const names=[];
  for (const [name,role] of module.table) {
    const spec=module.mod.parents.get(name);
    const stmt=module.mod.parents.get(spec);
    if (!/\/GLTFLoader\.m?js(?:$|[?#])/.test(stmt?.source?.value)) continue;
    if (role==='GLTFLoader') names.push({symbol:name.name,ref:stmt.source.value});
    if (role==='*' && spec.type==='ImportNamespaceSpecifier') names.push({symbol:name.name+'.GLTFLoader',ref:stmt.source.value});
  }
  check(names.length===1,'需要作品已导入的唯一 GLTFLoader 和同版本 Three.js');
  return names[0];
}
function place(ctx) {
  const {module,graph,record,info}=source(ctx), {mod}=record;
  const {layerId:id,start,end,x=0,y=0,z=0,width=1,height=1,depth=1,primitive}=ctx;
  const file=record.site.file;
  const space=namespace(record);
  const render=graph.program.sites[info.consumption];
  const call=module.consumers.find(c=>c.site.start===render.start && c.site.file===render.file);
  const seek=call && seekFunction(mod,call.call);
  check(['Group','Scene','Object3D'].includes(record.site.kind) && record.site.kind===info.kind &&
    ctx.parentId===ctx.evidence.node.id,'请选择已验证的三维场景或容器');
  check(seek && seek.fn.type==='FunctionDeclaration' && mod.parents.get(seek.fn)===mod.ast &&
    render.independent && mod.lookup(seek.fn,record.site.name)===record.binding && seek.fn.start>record.node.end &&
    ctx.frame.scope.kind==='instance','没有独立的场景时钟或可写入的实际 render 调用');
  check(space && mod.lookup(seek.fn,space.name)===space.binding,
    '需要作品实际使用的 Three.js 命名空间');
  check(typeof id==='string' && /^[A-Za-z_][\w.-]{0,95}$/.test(id) && !ctx.frame.byId.has(id),'请指定新的图层名称');
  check([x,y,z,width,height,depth,start,end].every(n=>Number.isFinite(n) && Math.abs(n)<=1e8) &&
    width>0 && height>0 && depth>0 && start>=0 && end>start && end<=ctx.frame.duration,
    '三维位置、大小或出现区间无效');
  check(!['bindTime','definition','args','volume','rate','offset','markup'].some(key=>ctx[key]!=null),
    '仅可指定三维位置、尺寸和出现区间');
  const identifiers=new Set([space.name]);
  let collision=false;
  walkScript(mod.ast,n=>{
    if (n.type==='Identifier') identifiers.add(n.name);
    if (n.type==='Literal' && n.value===id) collision=true;
  });
  check(!collision,'图层名称已被作品占用');
  let symbol=id.replace(/[.-]/g,'_');
  // Test the binding using the same ECMAScript grammar as the project,
  // including strict-mode reserved words and restricted binding names.
  try { acorn.parse('const '+symbol+'=0',{ecmaVersion:'latest',sourceType:'module'}); }
  catch { symbol='asset_'+symbol; }
  while (['','Resource','Material'].some(s=>identifiers.has(symbol+s)) ||
    ['window','document','globalThis'].includes(symbol)) symbol='asset_'+symbol;
  const key=(kind,name=symbol)=>siteKey(file,kind,name);
  const T=space.name;
  let staged={},geometry,lines=[],loaded,root='Mesh';
  if (primitive!=null) {
    check(![ctx.sourcePath,ctx.assetPath,ctx.bundle].some(x=>x!=null) &&
      ['box','plane','sphere'].includes(primitive),'请只指定一种基础几何体');
    const geometryArgs={
      box:['BoxGeometry',width,height,depth],plane:['PlaneGeometry',width,height],sphere:['SphereGeometry',width/2,32,20]
    }[primitive];
    geometry=geometryArgs[0];
    lines.push('const '+symbol+'Material = new '+T+'.MeshStandardMaterial({color:0xc1c6ff, roughness:0.6});');
    lines.push('const '+symbol+' = new '+T+'.Mesh(new '+T+'.'+geometry+'('+geometryArgs.slice(1).join(', ')+'), '+symbol+'Material);');
  } else {
    check([...module.table.values()].length>0,'模型和纹理需要作品使用标准 ES 模块');
    staged=materialize(ctx);
    check(ctx.expectedAsset==null || staged.assetPath===ctx.expectedAsset,'素材内容已变化');
    const kind=kindOf(staged.assetPath);
    check(kind==='model' || kind==='image','三维场景支持 GLTF、GLB 或图片纹理');
    const resource=symbol+'Resource', loader=kind==='model'?gltfLoader(module).symbol:T+'.TextureLoader';
    const ref=JSON.stringify(relative(pageOf(ctx.entry),staged.assetPath));
    lines.push('const '+resource+' = await new '+loader+'().loadAsync('+ref+');');
    if (kind==='model') {
      root='Group';
      loaded=key('GLTF',resource);
      lines.push('const '+symbol+' = new '+T+'.Group();',symbol+'.add('+resource+'.scene);');
    } else {
      loaded=key('Texture',resource);
      geometry='PlaneGeometry';
      lines.push(resource+'.colorSpace = '+T+'.SRGBColorSpace;',
        'const '+symbol+'Material = new '+T+'.MeshBasicMaterial({map:'+resource+', transparent:true});',
        'const '+symbol+' = new '+T+'.Mesh(new '+T+'.PlaneGeometry('+width+', '+height+'), '+symbol+'Material);');
    }
  }
  lines.push(symbol+'.name = '+JSON.stringify(id)+';',symbol+'.position.set('+[x,y,z].join(', ')+');',
    record.site.name+'.add('+symbol+');');
  const first=seek.fn.body.body.find(n=>!n.directive);
  const at=record.base+seek.fn.start, where=record.base+(first?.start??seek.fn.body.end-1);
  const time=seek.time.id.name;
  const edits=[{file,start:at,end:at,before:'',after:lines.join('\n')+'\n'},
    {file,start:where,end:where,before:'',after:symbol+'.visible = '+time+' >= '+start+' && '+time+' < '+end+';\n  '}];
  if (space.edit) edits.push(space.edit);
  const insert={source:key(root),label:id,root,geometry,loaded,parent:record.key,position:[x,y,z],start,end};
  const threeChange={insert,key:'add',scene:info.sceneSource,value:0,sources:[],camera:false,localClone:false,
    projection:false,lookAt:false,times:[start,(start+end)/2,end]};
  return {ok:true,...staged,edits,label:'三维摆放 · '+id,layerId:id,location:record.site,runtimeIds:[ctx.parentId],
    response:{threeChange,assetPath:staged.assetPath,placementWindow:{start,end}}};
}
function plan(ctx) {
  try { return place(ctx); } catch (error) { return {ok:false,reason:error.message}; }
}

// An explicit thumbnail request can load the same approved library and
// loader in a disposable, silent document. Do not replay the studio, its
// animation loop or a scene factory in order to measure a model.
function previewModel(ctx,assetPath,assets) {
  const graph=threeEvidence(ctx.files);
  const candidates=[];
  for (const module of graph?.modules??[]) {
    if (!module.consumers.length) continue;
    let loader;
    try { loader=gltfLoader(module); } catch { continue; }
    for (const {record} of module.consumers) {
      const {mod}=record;
      const id=mod.lookup(record.node.callee.object??record.node.callee)?.id;
      const ref=mod.parents.get(mod.parents.get(id))?.source?.value;
      if (!ref?.startsWith('.') || !loader.ref.startsWith('.')) continue;
      const addresses=[ref,loader.ref].map(r=>localReference(module.file,r));
      if (!addresses.every(file=>file && Object.hasOwn(ctx.files,file))) continue;
      candidates.push({owner:module.file,addresses});
    }
  }
  check(candidates.length && candidates.every(c=>String(c.addresses)===String(candidates[0].addresses)),
    '预览需要作品已引用的本地 Three.js 和 GLTFLoader');
  const {addresses}=candidates[0], entry='model-preview.html', files={};
  const imports=addresses.map(file=>JSON.stringify(relative(entry,file)));
  for (const file of addresses) Object.assign(files,sourceScope(ctx.files,file).files);
  check(![ctx.entry,entry,...candidates.map(c=>c.owner)].some(file=>Object.hasOwn(files,file)),
    '三维模块反向引用作品入口，不能隔离预览');
  files[entry]=`<!doctype html><meta charset="utf-8"><body style="margin:0"><canvas></canvas><script>
window.animationReview={ready:(async()=>{
  const [T,{GLTFLoader}]=await Promise.all([import(${imports[0]}),import(${imports[1]})]);
  const {scene}=await new GLTFLoader().loadAsync(${JSON.stringify(relative(entry,assetPath))});
  const bounds=new T.Box3().setFromObject(scene).getBoundingSphere(new T.Sphere());
  if (!(bounds.radius>0 && Number.isFinite(bounds.radius))) throw Error('无法确定模型边界');
  const r=bounds.radius, camera=new T.PerspectiveCamera(32,16/9,r/100,r*100);
  camera.position.copy(bounds.center).add(new T.Vector3(1.4,1,3.8).multiplyScalar(r));
  camera.lookAt(bounds.center);
  const world=new T.Scene(), lamp=new T.DirectionalLight(0xfff6ed,2);
  lamp.position.set(3,4,5);
  world.add(scene,lamp,new T.HemisphereLight(0xffffff,0xa5aac6,2));
  const canvas=document.querySelector('canvas');
  const renderer=new T.WebGLRenderer({canvas,antialias:true,alpha:true,preserveDrawingBuffer:true});
  renderer.setSize(640,360);
  renderer.render(world,camera);
  if (!renderer.info.render.calls) throw Error('模型没有可见几何体');
  return canvas.toDataURL('image/png');
})()};
</script>`;
  return {entry,files,assetPath,assets};
}
// Catalogue a loader at its real JS argument and follow only direct
// resource → material → mesh or GLTF.scene → parent edges. Preserve a
// plain source link when ownership is dynamic or unresolved.
function spatialUses(files,placements) {
  const result=new Map(), graph=threeEvidence(files);
  const clock=new Map(placements.filter(p=>p.site).map(p=>[p.site.key,p.projection]));
  for (const m of graph?.modules??[]) {
    const {mod,declarations}=m;
    const add=(ref,owner)=>{
      if (!owner?.site.independent || !ref?.site.independent) return;
      const arg=ref.node.argument.arguments[0];
      if (arg?.type!=='Literal' || typeof arg.value!=='string') return;
      const {file,start,end}=ref.location(arg);
      const key=file+':'+(start+1);
      if (!result.has(key)) result.set(key,[]);
      const window=clock.get(owner.key);
      result.get(key).push({file,start:start+1,end:end-1,threeSource:owner.key,symbol:owner.site.name,time:window?.start});
    };
    for (const record of declarations.values()) {
      if (record.site.kind==='GLTF') {
        for (const use of record.binding.uses) {
          const member=mod.parents.get(use), call=mod.parents.get(member);
          if (member.object===use && member.property?.name==='scene' && call?.arguments?.includes(member) &&
              !call.callee.computed && call.callee.property?.name==='add') add(record,declarations.get(mod.lookup(call.callee.object)));
        }
      }
      if (record.site.kind!=='Mesh') continue;
      const arg=record.node.arguments[1];
      const material=arg?.type==='Identifier'?declarations.get(mod.lookup(arg))?.node:arg;
      const options=material?.type==='NewExpression' ? material.arguments[0] : null;
      for (const prop of options?.properties??[]) {
        if (prop.computed || prop.key?.name!=='map' || prop.value?.type!=='Identifier') continue;
        const texture=declarations.get(mod.lookup(prop.value));
        if (texture?.site.kind==='Texture') add(texture,record);
      }
    }
  }
  return result;
}
module.exports={plan,previewModel,spatialUses};
