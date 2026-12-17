'use strict';

const fs=require('node:fs');
const path=require('node:path');
const {createHash}=require('node:crypto');
const {dependencyPath}=require('./runtime/engine/discovery.cjs');
const {parseScript,resourceBase,markupReferences,cssReferences}=require('./runtime/engine/source-scope.cjs');
const {parseMarkup,embedded,validateSource}=require('./runtime/engine/source-syntax.cjs');
const {walkScript,sourceIndex,callable}=require('./runtime/engine/source-graph.cjs');
const {place,definitions,pageOf,relative,scalarLiteral}=require('./asset-components.cjs');
const {discover}=require('./placement-source.cjs');
const {readBytes,snapshotBytes}=require('./runtime/poc/resources.cjs');

const ext=name=>path.posix.extname(name).toLowerCase();
const source=name=>/^\.(?:svg|html?|css|m?js)$/.test(ext(name));
const digest=data=>createHash('sha256').update(data).digest('hex');
const check=(ok,message)=>{if (!ok) throw Object.assign(Error(message),{code:'ASSET_BOUNDARY'});};
const types={
  image:['png','jpg','jpeg','webp','gif','bmp','avif','ico'],
  svg:['svg'],audio:['aif','aiff','wav','mp3','m4a','flac','aac','ogg','opus'],
  video:['mp4','m4v','mov','webm'], model:['gltf','glb'], html:['html','htm'], style:['css'], script:['js','mjs']
};
function kindOf(file) {
  return Object.entries(types).find(([,exts])=>exts.includes(ext(file).slice(1)))?.[0]??'dependency';
}

function readExternal(root,name) {
  check(dependencyPath(name),'未获准的素材路径 '+name);
  const loc=path.join(root,name);
  check(fs.realpathSync(loc)===loc,'素材路径包含符号链接');
  const fd=fs.openSync(loc,fs.constants.O_RDONLY|fs.constants.O_NOFOLLOW|fs.constants.O_NONBLOCK);
  try {
    const before=fs.fstatSync(fd,{bigint:true});
    check(before.isFile() && before.nlink===1n,'只允许单链接普通文件');
    check(!source(name) || before.size<=snapshotBytes,'源码组件超过可编辑快照大小');
    const bytes=readBytes(fd,0,Number(before.size));
    const after=fs.lstatSync(loc,{bigint:true});
    check(['ino','dev','size','ctimeNs'].every(k=>after[k]===before[k]) && fs.realpathSync(loc)===loc,'读取期间素材已变化');
    return bytes;
  } finally { fs.closeSync(fd); }
}

function localPath(owner,ref) {
  if (!ref || ref.startsWith('#') || /^data:/i.test(ref)) return;
  check(!/^[a-z][\w+.-]*:|^\/|\\|\0/i.test(ref),'素材依赖必须使用相对路径');
  const raw=decodeURIComponent(ref.split(/[?#]/)[0]);
  const name=path.posix.normalize(path.posix.join(path.posix.dirname(owner),raw));
  check(dependencyPath(name),'无法在授权目录中解析依赖 '+ref);
  return name;
}

// Source locations belong to the actual import/attribute, never every equal
// string in a file. Resolve module and document URLs against different bases.
function dependencySites(file,text,page=file,strict=false) {
  const sites=[];
  function add(owner,ref,start,end,document=false) {
    try {
      const name=localPath(owner,ref);
      if (!name) return;
      check(text.slice(start,end)===ref,'引用包含转义，不能安全迁移 '+ref);
      sites.push({name,start,end,document,tail:ref.slice(ref.split(/[?#]/)[0].length)});
    } catch (e) { if (strict) throw e; }
  }
  function css(value,at) {
    let refs;
    try { refs=cssReferences(value); } catch (error) { if (strict) throw error; return; }
    for (const {ref,start,end} of refs) add(file,ref,at+start,at+end);
  }
  function script(value,at,module) {
    const tree=parseScript(file,value,module,true);
    walkScript(tree,node=>{
      const esm=['ImportDeclaration','ExportNamedDeclaration','ExportAllDeclaration','ImportExpression'].includes(node.type);
      const base=esm ? file : resourceBase(node,file,page);
      const operand=esm ? node.source : base && node.arguments[0];
      if (operand) {
        if (typeof operand.value!=='string') {
          if (strict) check(false,'动态资源路径无法随素材自动迁移');
          return;
        }
        if (strict && esm) check(operand.value.startsWith('./') || operand.value.startsWith('../'),'模块引用需提供相对路径及其依赖');
        add(base,operand.value,at+operand.start+1,at+operand.end-1,!esm && base===page && file!==page);
      }
      for (const {ref,start,end} of markupReferences(node)) add(page,ref,at+start,at+end,true);
    });
  }
  if (/^\.m?js$/.test(ext(file))) script(text,0,true);
  if (ext(file)==='.css') css(text,0);
  if (/\.(?:html?|svg)$/i.test(file)) {
    function visit(node) {
      const loc=node.sourceCodeLocation;
      for (const attr of node.attrs??[]) {
        if (node.tagName==='base' && strict) check(false,'带有 base 的组件需要先明确资源根目录');
        const source=loc?.attrs?.[attr.name]??loc?.attrs?.['xlink:'+attr.name];
        if (!source) continue;
        const at=text.indexOf(attr.value,source.startOffset+attr.name.length+1);
        if (attr.name==='style') css(attr.value,at);
        if (strict && attr.name==='srcset') check(false,'请先将多候选图像明确为可迁移的引用');
        if (['src','poster','xlink:href'].includes(attr.name) ||
            attr.name==='href' && ['use','link','image'].includes(node.tagName)) {
          add(file,attr.value,at,at+attr.value.length);
        }
      }
      if (['script','style'].includes(node.tagName) && loc) {
        const value=embedded(node,text);
        if (node.tagName==='style') css(value.text,value.start);
        else {
          const type=node.attrs.find(a=>a.name==='type')?.value;
          if (!type || type==='module' || /javascript/.test(type)) script(value.text,value.start,type==='module');
        }
      }
      for (const child of node.childNodes??[]) visit(child);
      if (node.content) visit(node.content);
    }
    visit(parseMarkup(file,text,(_,message)=>{if (strict) check(false,message);}));
  }
  return sites;
}

function gltfDocument(file,bytes) {
  let json=bytes;
  if (ext(file)==='.glb') {
    check(bytes.length>=20 && bytes.readUInt32LE()===0x46546c67 && bytes.readUInt32LE(4)===2 &&
      bytes.readUInt32LE(8)===bytes.length && bytes.readUInt32LE(16)===0x4e4f534a &&
      bytes.readUInt32LE(12)<=bytes.length-20,'无效的 GLB 2 文件');
    json=bytes.subarray(20,20+bytes.readUInt32LE(12));
  }
  const model=JSON.parse(new TextDecoder('utf8',{fatal:true}).decode(json));
  check(model?.asset?.version==='2.0' && Array.isArray(model.scenes) && model.scenes.length,'缺少 GLTF 2 场景');
  return model;
}

function workspaceBytes(context,name) {
  if (Object.hasOwn(context.files,name)) return Buffer.from(context.files[name]);
  return context.pending?.get(name) ?? context.diskResources?.read(name);
}

// Traverse only requested files and their explicit dependency edges. A
// favorite is a transport of standard files, never a dependency of playback.
function collect(context) {
  const {sourcePath,bundle,assetPath,entry}=context;
  check([sourcePath,bundle,assetPath].filter(x=>x!=null).length===1,'请明确选择一个素材来源');
  const external=typeof sourcePath==='string', project=typeof assetPath==='string';
  if (external) check(path.isAbsolute(sourcePath) && !sourcePath.split(path.sep).includes('.motif'),'需要明确授权的文件');
  const root=external ? fs.realpathSync(path.dirname(sourcePath)) : null;
  const first=external ? path.basename(sourcePath) : project ? assetPath : bundle?.entry;
  check(dependencyPath(first) && kindOf(first)!=='dependency','不支持该素材类型');
  const items=new Map();
  const page=project ? pageOf(entry) : bundle?.page??
    (/\.m?js$/i.test(first) ? path.posix.join(path.posix.dirname(first),'index.html') : first);
  check(dependencyPath(page),'非法的组件文档路径');
  function visit(file) {
    if (items.has(file)) return;
    check(dependencyPath(file),'依赖路径非法');
    let bytes;
    if (external) bytes=readExternal(root,file);
    else if (project) bytes=workspaceBytes(context,file);
    else {
      const encoded=bundle.files?.[file];
      check(typeof encoded==='string','收藏缺少依赖 '+file);
      bytes=Buffer.from(encoded,'base64');
      check(bytes.toString('base64')===encoded,'收藏数据损坏');
    }
    check(bytes?.length,'素材文件缺失或为空 '+file);
    const item={bytes,sites:[]};
    items.set(file,item);
    if (source(file)) {
      check(bytes.length<=snapshotBytes,'源码超过可编辑快照上限');
      item.text=new TextDecoder('utf-8',{fatal:true}).decode(bytes);
      validateSource(file,item.text);
      item.sites=dependencySites(file,item.text,page,true);
    } else if (kindOf(file)==='model') {
      const model=gltfDocument(file,bytes);
      for (const obj of [...model.buffers??[],...model.images??[]]) {
        const name=localPath(file,obj.uri);
        if (name) item.sites.push({name,obj,tail:obj.uri.slice(obj.uri.split(/[?#]/)[0].length)});
      }
      if (item.sites.length) {
        check(ext(file)==='.gltf','外部依赖的二进制 GLB 需要先打包为独立文件');
        item.model=model;
      }
    }
    for (const site of item.sites) visit(site.name);
  }
  visit(first);
  return {first,items,project,page};
}

function portable(context) {
  const {first,items,page}=collect(context);
  return {entry:first,page,files:Object.fromEntries([...items].map(([file,item])=>[file,item.bytes.toString('base64')]))};
}

function materialize(context) {
  const {first,items,project}=collect(context);
  if (project) return {assetPath:first,assets:[],sources:{}};
  const names=new Map(),assets=new Map(),sources={},visiting=new Set();
  function place(file) {
    if (names.has(file)) return names.get(file);
    check(!visiting.has(file),'跨项目循环依赖无法独立迁移');
    visiting.add(file);
    const item=items.get(file);
    let text=item.text, bytes=item.bytes;
    for (const site of item.sites.slice().sort((a,b)=>b.start-a.start)) {
      const target=place(site.name);
      const base=site.document ? pageOf(context.entry) : 'assets/'+path.posix.basename(file);
      const href=relative(base,target)+site.tail;
      if (site.obj) { site.obj.uri=href; continue; }
      text=text.slice(0,site.start)+href+text.slice(site.end);
    }
    visiting.delete(file);
    if (item.model) bytes=Buffer.from(JSON.stringify(item.model));
    if (text!=null) bytes=Buffer.from(text);
    const key=digest(bytes);
    let base=path.basename(file,path.extname(file)).replace(/-[0-9a-f]{16}$/,'').replace(/[^a-zA-Z0-9_-]+/g,'-').slice(0,48);
    const suffix=ext(file);
    let target='assets/'+(base||'item')+'-'+key.slice(0,16)+suffix;
    const known=[...context.existingAssets,...Object.keys(context.files),...assets.keys(),...Object.keys(sources)];
    // Different module locations can change resolution. Only reuse an existing
    // source with identical rewritten references under the destination folder.
    const reused=known.find(name=>{
      if (ext(name)!==suffix || (source(file)||item.model) && path.posix.dirname(name)!=='assets') return false;
      if (Object.hasOwn(sources,name)) return sources[name]===text;
      if (Object.hasOwn(context.files,name)) return context.files[name]===text;
      if (assets.has(name)) return assets.get(name).equals(bytes);
      if (context.pending.has(name)) return context.pending.get(name).equals(bytes);
      return context.diskResources.hash(name)===key || name===target && context.diskResources.read(name)?.equals(bytes);
    });
    if (reused) target=reused;
    else {
      check(!known.includes(target),'同名素材已被修改，未覆盖已有文件');
      if (text!=null) sources[target]=text;
      else assets.set(target,bytes);
    }
    names.set(file,target);
    return target;
  }
  const assetPath=place(first);
  return {assetPath,assets:[...assets],sources};
}

function planAdd(context) {
  try {
    const staged=materialize(context);
    if (!staged.assets.length && !Object.keys(staged.sources).length)
      return {ok:false,reason:'工程中已有相同内容的素材',failure:{assetPath:staged.assetPath}};
    return {ok:true,...staged,label:'导入素材',response:{assetPath:staged.assetPath}};
  } catch (error) { return {ok:false,reason:error.message}; }
}

function preview(context) {
  const {applyRanges}=require('./source-translator.cjs');
  const {first,items}=collect(context);
  const files={},assets={};
  for (const [file,item] of items) {
    if (item.text!=null) files[file]=item.text;
    else assets[file]=item.bytes.toString('base64');
  }
  const kind=kindOf(first);
  if (kind==='model') return require('./three-assets.cjs').previewModel(context,first,assets);
  check(['image','svg','html','style','script','video','audio'].includes(kind),'该文件需要已绑定的场景才能预览');
  const entry='preview-'+digest(items.get(first).bytes).slice(0,16)+'.js';
  check(!files[entry],'预览入口冲突');
  files[entry]='export const duration=4;\nexport function frameSVG(t){return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 640 360"></svg>`}';
  const start=files[entry].indexOf('<svg');
  const plan=place({entry,files,layerId:'preview_'+digest(items.get(first).bytes).slice(0,12),start:0,end:4,
    definition:context.definition,args:context.args,bindTime:context.bindTime,width:640,height:360,
    sourceHint:{file:entry,start,end:files[entry].indexOf('>',start)+1,kind:'tag'}},
    {assetPath:first,sources:{},assets:[]},kind);
  check(plan.ok,plan.reason);
  files[entry]=applyRanges(files[entry],plan.edits,entry);
  return {entry,files,assets,assetPath:first};
}

function detail(context) {
  const staged=materialize(context);
  const file=staged.assetPath,kind=kindOf(file);
  const files={...context.files,...staged.sources};
  let svg;
  if (kind==='svg') {
    svg=files[file];
    for (const site of dependencySites(file,svg,file,true).sort((a,b)=>b.start-a.start))
      svg=svg.slice(0,site.start)+relative(pageOf(context.entry),site.name)+site.tail+svg.slice(site.end);
  }
  return {file,kind,svg};
}

// List and configure exchange the same scalar values. Spelling, escapes and
// comments stay in source until the corresponding value actually changes.
function argumentValue(node) {
  if (node.type==='Literal' && (Number.isFinite(node.value) || typeof node.value==='boolean' ||
      typeof node.value==='string')) return node.value;
  if (node.type==='UnaryExpression' && node.argument.type==='Literal' && Number.isFinite(node.argument.value)) {
    if (node.operator==='-') return -node.argument.value;
    if (node.operator==='+') return node.argument.value;
  }
}

function planArguments(context) {
  try {
    const {files,entry,frame,evidence:ev,args}=context;
    const node=ev.node,origin=node.origin,index=sourceIndex(files);
    const p=discover(files,entry)[origin?.placementIndex];
    const reject='无法证明当前图层来自独立生成器调用';
    check(!ev.references && p && !p.reason && p.projection.label===node.domId && p.type==='guard' &&
      p.mod.file===entry && p.body.type==='TemplateLiteral' && p.body.expressions.length===1 &&
      p.body.quasis[0].value.cooked.startsWith('<g ') && p.body.quasis[1].value.cooked.trim()==='</g>',reject);
    check(!context.scope && frame.scope?.kind!=='window' && node.tag==='g',reject);
    const path=node.elementPath;
    const children=[...frame.byId.values()].filter(item=>item?.runtime && item.elementPath?.length>path.length &&
      path.every((n,i)=>item.elementPath[i]===n));
    check(!children.some(child=>child.locked),'有已锁定的成员');
    const call=p.body.expressions[0];
    check(call.type==='CallExpression' && call.callee.type==='Identifier',reject);
    const binding=p.mod.lookup(call.callee),def=index.resolve(p.mod,call.callee);
    const file=binding?.from??entry;
    const component=definitions(index,file,entry).find(item=>item.target.node===def?.node);
    const bound=p.clock.kind==='static'?0:1;
    check(component && Array.isArray(args) && call.arguments.length===component.target.node.params.length &&
      call.arguments.length===bound+args.length && (!bound || call.arguments[0]===p.clock.node),reject);
    const edits=[];
    function replace(start,end,after) {
      const before=files[entry].slice(start,end);
      if (before!==after) edits.push({file:entry,start,end,before,after});
    }
    call.arguments.slice(bound).forEach((n,i)=>{
      const value=argumentValue(n);
      check(value!==undefined,'该参数由表达式驱动，不能直接替换为常量');
      if (value===args[i]) return;
      const text=scalarLiteral(args[i]);
      if (n.type==='UnaryExpression') {
        // The sign and literal can be separated by parentheses or comments.
        const negative=text.startsWith('-');
        replace(n.start,n.start+1,negative?'-':'');
        replace(n.argument.start,n.argument.end,negative?text.slice(1):text);
      } else replace(n.start,n.end,text);
    });
    check(edits.length,'实例参数未变化');
    const {start,end}=p.projection;
    return {ok:true,edits,label:'修改实例参数',runtimeIds:children.map(n=>n.id),response:{placementWindow:{start,end}}};
  } catch (error) { return {ok:false,reason:error.message}; }
}

function planPlace(context) {
  try {
    const staged=materialize(context);
    if (context.expectedAsset!=null) check(context.expectedAsset===staged.assetPath,'资源在生成候选期间已变化');
    return place(context,staged,kindOf(staged.assetPath));
  } catch (error) { return {ok:false,reason:error.message}; }
}

function catalog(context) {
  const {entry,files}=context, index=sourceIndex(files);
  const known=new Set([...Object.keys(files),...context.existingAssets]);
  const placements=discover(files,entry);
  const refs=new Map(),items=[];
  const spatial=require('./three-assets.cjs').spatialUses(files,placements);
  function use(file,start,end) {
    const owner=placements.find(p=>p.mod.file===file && start>=p.body.start && end<=p.body.end);
    const raw=files[file].slice(Math.max(0,start-2048),start);
    const id=/\bid\s*=\s*["']([\w.-]+)["'][^<>]*$/.exec(raw)?.[1];
    return {file,start,end,layerId:owner?.projection.label??id,time:owner?.projection.start};
  }
  const calls=new Map();
  for (const [file,source] of Object.entries(files)) {
    let sites;
    try { sites=dependencySites(file,source,pageOf(entry)); }
    catch { continue; }
    for (const {name,start,end} of sites) {
      if (!refs.has(name)) refs.set(name,[]);
      refs.get(name).push(...(spatial.get(file+':'+start)??[use(file,start,end)]));
    }
    if (kindOf(file)!=='script') continue;
    const mod=index.moduleFor(file);
    if (!mod) continue;
    walkScript(mod.ast,node=>{
      if (node.type!=='CallExpression' || node.callee.type!=='Identifier') return;
      const target=index.resolve(mod,node.callee)?.node;
      if (!target || !callable(target)) return;
      if (!calls.has(target)) calls.set(target,[]);
      const owner=placements.find(p=>p.mod.file===file && p.body.expressions?.[0]===node);
      const bound=owner?.clock.node && owner.clock.node===node.arguments[0];
      const args=(bound || owner?.clock.kind==='static') && node.arguments.length===target.params.length ?
        node.arguments.slice(bound?1:0).map(argumentValue) : undefined;
      calls.get(target).push({...use(file,node.start,node.end),
        args:args?.every(v=>v!==undefined) ? args : undefined});
    });
  }
  for (const file of new Set([...known,...refs.keys()])) {
    const kind=kindOf(file),missing=!known.has(file);
    if (kind==='dependency' && !missing) continue;
    items.push({path:file,kind,missing,uses:refs.get(file)??[]});
    if (kind==='script'&&!missing) for (const def of definitions(index,file,entry))
      items.push({path:file,kind:'generator',missing:false,definition:def.name,firstParameter:def.firstParameter,parameters:def.parameters,
        uses:calls.get(def.target.node)??[]});
  }
  return {items};
}

module.exports={planAdd,planPlace,portable,materialize,workspaceBytes,kindOf,dependencySites,gltfDocument,catalog,planArguments,detail,preview};
