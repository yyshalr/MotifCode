'use strict';

// Source translation for one presented object. The adapter records facts,
// while this planner proves an owner, a scope and a narrowly typed write.
const {threeEvidence,constructor}=require('./runtime/engine/three.cjs');
const {walkScript}=require('./runtime/engine/source-graph.cjs');
const requireProof=(condition,reason)=>{ if (!condition) throw Error(reason); };
const literals=n=>n?.type==='Literal' && Number.isFinite(n.value)?n.value:
  n?.type==='UnaryExpression' && n.operator==='-' && Number.isFinite(n.argument.value)?-n.argument.value:undefined;
const opaque='属性由程序、别名或其他调用驱动，不能替换为固定值';
const axes=['x','y','z'];
const transforms=['position','rotation','scale'];
const constructorKeys={
  PerspectiveCamera:['fov','aspect','near','far'], OrthographicCamera:['left','right','top','bottom','near','far'],
  DirectionalLight:['color','intensity'],AmbientLight:['color','intensity'],PointLight:['color','intensity','distance','decay'],
  HemisphereLight:['color',null,'intensity'],SpotLight:['color','intensity','distance','angle','penumbra','decay'],
  RectAreaLight:['color','intensity']
};
const materialKeys=['roughness','metalness','opacity','emissiveIntensity','shininess','color','emissive'];
const isColor=key=>['color','material.color','material.emissive'].includes(key);
const colorString=value=>'#'+Math.round(value).toString(16).padStart(6,'0');
function normalize(key,value,values) {
  if (isColor(key)) {
    requireProof(/^#[\da-f]{6}$/i.test(value),'请输入六位十六进制颜色');
    return parseInt(value.slice(1),16);
  }
  const v=Number(value);
  requireProof((typeof value==='number' || typeof value==='string' && value.trim()) &&
    Number.isFinite(v) && Math.abs(v)<=1e8,'请提供有限的属性值');
  if (['material.opacity','material.metalness','material.roughness','penumbra'].includes(key))
    requireProof(0<=v && v<=1,'此属性必须在 0 与 1 之间');
  if (['intensity','distance','decay','material.emissiveIntensity','material.shininess'].includes(key))
    requireProof(v>=0,'不能为负值');
  if (['aspect','zoom'].includes(key)) requireProof(v>0,'投影比例必须为正');
  if (key==='near') requireProof((values.fov===undefined?v>=0:v>0)&&v<values.far,'近裁面数值不合法');
  if (key==='far') requireProof(v>values.near,'远裁面必须大于近裁面');
  if (key==='fov') requireProof(v>0 && v<180,'视野角必须在 0 与 180 度之间');
  if (key==='angle') requireProof(v>0 && v<=Math.PI/2,'角度应在 0 与 π/2 弧度之间');
  if (['left','right','top','bottom'].includes(key)) {
    const box={...values,[key]:v};
    requireProof(box.right>box.left && box.top>box.bottom,'正交投影窗口无效');
  }
  return v;
}
function source(context) {
  const node=context.evidence?.node, info=node?.three;
  const graph=threeEvidence(context.files);
  const record=graph?.records.get(info?.source);
  requireProof(node?.runtime && !context.frame?.preview && !node.locked,'当前三维对象未就绪或已锁定');
  requireProof(!info?.warning,info?.warning);
  requireProof(info && record?.site.independent && !['GLTF','Texture'].includes(record.site.kind) && node.identityStability!=='structural' &&
    graph.records.get(info.sceneSource)?.site.kind==='Scene' &&
    graph.records.get(info.renderer)?.site.kind==='WebGLRenderer' && graph.program.sites[info.consumption]?.kind==='render',
    '需要唯一的构造、场景和实际摄影机证据');
  requireProof(context.frame.scope.kind==='instance' || context.frame.scope.kind==='document',
    '当前来源不能按所选时间范围修改三维对象');
  requireProof(!record.exported,'对象通过模块导出，无法确认其他文件的消费范围');
  const module=graph.modules.find(m=>m.mod===record.mod);
  checkObjectConsumers(record,module);
  return {record,graph,module,info,node};
}

function references(record) {
  const {mod,binding}=record, refs=[];
  for (const n of binding.uses) {
    let expression=n, parent=mod.parents.get(n);
    const path=[];
    while (parent?.type==='MemberExpression' && parent.object===expression) {
      if (parent.computed && typeof parent.property.value!=='string') { path.push('?'); break; }
      path.push(parent.computed?parent.property.value:parent.property.name);
      expression=parent;
      parent=mod.parents.get(expression);
    }
    refs.push({n,path,expression,parent});
  }
  return refs;
}
function statement(record,n) {
  const {mod}=record;
  while (n && n!==mod.ast) {
    if (mod.parents.get(n)===mod.ast) return ['VariableDeclaration','ExpressionStatement','ExportNamedDeclaration'].includes(n.type)?n:null;
    if (/Function|IfStatement|ConditionalExpression|LogicalExpression|Switch|Loop|For|While|Try/.test(n.type)) break;
    n=mod.parents.get(n);
  }
}
function receiver(module,call) {
  return module.declarations.get(module.mod.lookup(call?.callee?.object));
}
function checkUse(module,ref) {
  const {parent:p}=ref;
  if (p.type==='CallExpression' && !p.callee.computed) {
    const verb=p.callee.property?.name;
    if (verb==='render' && module.consumers.some(c=>c.call===p)) return;
    if (verb==='add' && ['Scene','Object3D','Group','Mesh'].includes(receiver(module,p)?.site.kind)) return receiver(module,p);
  }
  if (p.type==='NewExpression' && [...module.declarations.values()].some(r=>r.node===p && r.site.kind==='AnimationMixer')) return;
  requireProof(false,opaque);
}

// A Mesh clone shares its material and inherits transforms. Cloning a
// containing group has the same effect, even if it never renders here.
function checkObjectConsumers(record,module,seen=new Set()) {
  if (seen.has(record)) return;
  seen.add(record);
  requireProof(!record.exported,'另一个模块可能使用此对象');
  for (const ref of references(record)) {
    const [root]=ref.path;
    if (!root) {
      const parent=checkUse(module,ref);
      if (parent) checkObjectConsumers(parent,module,seen);
    } else {
      requireProof(!['clone','copy','toJSON','children','getObjectById','getObjectByName','getObjectByProperty',
        'getObjectsByProperty','traverse','traverseVisible','?'].includes(root),
        '对象或其上级存在副本或间接引用，无法确认其他时段的影响范围');
    }
  }
}

function propertyWrites(record,key,module,prefix=[]) {
  checkObjectConsumers(record,module);
  const [root,axis]=key.split('.');
  const values=[];
  for (const ref of references(record)) {
    const {parent:p,expression}=ref;
    const path=ref.path.slice(prefix.length);
    if (!ref.path.length) continue;
    if (!prefix.every((x,i)=>x===ref.path[i])) continue;
    const [component,member]=path;
    if (!component || component==='?' || member==='?' ||
        prefix.length && ['clone','copy','toJSON'].includes(component)) throw Error(opaque);
    if (transforms.includes(root)) {
      if (['matrix','matrixWorld','matrixAutoUpdate','applyMatrix4','setRotationFromMatrix','attach','copy'].includes(component) ||
          root==='rotation' && ['lookAt','quaternion','rotateOnAxis','rotateOnWorldAxis','rotateX','rotateY','rotateZ'].includes(component) ||
          root==='position' && component.startsWith('translate')) throw Error(opaque);
    }
    if (component!==root) continue;
    let value;
    if (p.type==='CallExpression' && p.callee===expression) {
      if (root==='lookAt' && path.length===1 || member==='set' && path.length===2 && axis)
        value=p.arguments[axes.indexOf(axis)];
      else if (['setHex','set'].includes(member) && !axis && path.length===2) value=p.arguments[0];
      else throw Error(opaque);
    } else if (p.type==='AssignmentExpression' && p.left===expression && p.operator==='=') {
      if (member && member!==axis && axes.includes(member)) continue;
      if (path.length!==(axis?2:1) || member!==axis) throw Error(opaque);
      value=p.right;
    } else throw Error(opaque);
    requireProof(value && statement(record,p),opaque);
    values.push(value);
  }
  requireProof(values.length<2,opaque);
  return values[0];
}

function patch(record,n,after) {
  const {file,start,end}=record.location(n);
  return {file,start,end,before:record.mod.text.slice(n.start,n.end),after};
}
function insert(record,content) {
  const at=statement(record,record.node);
  requireProof(at && at.type==='VariableDeclaration' && at.declarations.at(-1)?.init===record.node,'无法在构造后安全插入属性');
  const start=record.base+at.end;
  return {file:record.site.file,start,end:start,before:'',after:'\n'+content};
}
function materialField(node,key) {
  if (!node.arguments.length) return;
  const options=node.arguments[0];
  requireProof(options?.type==='ObjectExpression' && options.properties.every(p=>p.type==='Property' &&
    !p.computed && p.kind==='init' && !p.method),'材质来自动态选项');
  const matches=options.properties.filter(p=>(p.key.name??p.key.value)===key);
  requireProof(matches.length<=1,opaque);
  return matches[0]?.value;
}

function materialOwner(ctx,state,key) {
  const {record,graph,info,module}=state;
  const arg=record.node.arguments[1];
  const material=graph.records.get(info.materialSource);
  if (!material) {
    const base=arg?.type==='CallExpression' && module.declarations.get(record.mod.lookup(arg.callee.object));
    const clone=base?.site?.independent && base.site.kind===info.materialKind && !arg.callee.computed &&
      arg.callee.property?.name==='clone' && !arg.arguments.length;
    const literal=arg?.type==='NewExpression' && constructor(record.mod,record.table,arg)===info.materialKind;
    requireProof((clone||literal) && info.material && info.materialKind?.endsWith('Material') &&
      !info.materialKind.includes('Shader'),'无法证明材质所有权');
    const value=propertyWrites(record,key,module,['material']) ?? (literal ? materialField(arg,key):undefined);
    return {record,value,owners:[record],cloned:clone};
  }
  requireProof(!material.exported && material.site.independent && material.mod===record.mod && !material.site.kind.includes('Shader') &&
    arg?.type==='Identifier' && record.mod.lookup(arg)===material.binding,'材质绑定不明确或包含自定义着色器');
  const owners=[], copies=[];
  for (const ref of references(material)) {
    if (ref.path.length) {
      if (ref.path.length===1 && ref.path[0]==='clone' && ref.parent.type==='CallExpression' &&
          ref.parent.callee===ref.expression && !ref.parent.arguments.length) {
        const consumer=record.mod.parents.get(ref.parent);
        const owner=[...module.declarations.values()].find(item=>item.node===consumer);
        requireProof(owner?.site.independent && consumer.arguments[1]===ref.parent,'存在未解决的材质副本');
        // A clone inherits every field set before construction, even
        // when its mesh is absent or has since overridden another field.
        copies.push(owner);
        continue;
      }
      throw Error('共享材质仍有运行时写入或间接使用');
    }
    const owner=[...module.declarations.values()].find(item=>item.node===ref.parent);
    requireProof(owner?.site.independent && owner.node.arguments[1]===ref.n,'存在未解析的材质引用');
    requireProof(!propertyWrites(owner,key,module,['material']),'实例对材质有单独写入');
    owners.push(owner);
  }
  requireProof(owners.includes(record),'无法定位材质的实际使用点');
  return {record:material,owners:owners.concat(copies),copies,value:materialField(material.node,key)};
}

function plan(ctx) {
  const {key}=ctx, state=source(ctx), {record,info,module}=state;
  const [component,axis]=key.split('.');
  const vector=transforms.includes(component) || component==='lookAt';
  const mat=component==='material';
  const fields=constructorKeys[record.site.kind]??[];
  const projection=record.site.kind.endsWith('Camera') && !vector;
  requireProof(vector ? axes.includes(axis) : mat ? materialKeys.includes(axis) : fields.includes(key)||projection&&key==='zoom',
    '没有对应的三维属性');
  requireProof(key===(vector || mat?component+'.'+axis:component),'属性路径不明确');
  requireProof(component==='lookAt' || Object.hasOwn(info.values,key),'运行结果中没有该属性');
  if (vector) requireProof(!(info.mixers??[]).some(m=>m.tracks.some(t=>t.name==='.'+component ||
    t.name==='.'+component+'['+axis+']' || component==='rotation' && t.name==='.quaternion')),
    '该属性由原生剪辑驱动，请编辑真实轨道');
  const owner=mat ? materialOwner(ctx,state,axis) : {record,owners:[record]};
  let n=mat?owner.value:propertyWrites(record,key,module);
  if (!mat && !vector && !n && fields.includes(key)) n=record.node.arguments[fields.indexOf(key)];
  if (component==='lookAt') requireProof(n && info.camera!==false,'没有来自明确朝向的摄影机');
  const v=normalize(key,ctx.value,info.values);
  const value=isColor(key)?'0x'+v.toString(16).padStart(6,'0'):String(v);
  const touched=owner.owners.map(item=>[...ctx.frame.byId.values()].find(node=>node?.three?.source===item.key));
  const shared=owner.owners.length>1;
  const affectedObjects=owner.owners.map((r,i)=>touched[i]?.id??r.site.file+'#'+r.site.name);
  const local=shared && ctx.scope==='local';
  const canLocal=!shared || !!statement(record,record.node);
  const canGlobal=shared && !owner.copies?.length && touched.every(node=>node?.runtime && !node.locked &&
    node.three.material===info.material && !node.three.warning);
  const scopeInfo={scopeKind:shared?'definition':'instance',canLocal,canGenerator:false,canGlobal,requiresChoice:shared,
    affectedObjects,affectedIntervals:[],callsiteFile:record.site.file,definitionFile:owner.record.site.file,
    reason:shared?(canGlobal?'多个构造使用同一材质。可仅为当前实例复制材质，或明确确认所有消费者。':
      '存在继承属性的副本、未呈现或锁定的使用点，仅能为当前实例复制材质。'):undefined};
  if (shared && !ctx.scope) return {ok:false,needsScopeConfirmation:true,scopeInfo,reason:scopeInfo.reason};
  requireProof(ctx.scope==null || ctx.scope==='local' || shared && ctx.scope==='global','所选范围与三维属性来源不符');
  if (shared && !local) requireProof(canGlobal,scopeInfo.reason);
  const edits=[];
  const symbol=record.site.name;
  const assignment=(ref,k)=>isColor(key)?ref+'.'+k+'.setHex('+value+');':ref+'.'+k+' = '+value+';';
  if (local) {
    const a=record.node.arguments[1];
    edits.push(patch(record,a,a.name+'.clone()'),insert(record,assignment(symbol,key)));
  } else if (n) {
    requireProof(literals(n)!=null || isColor(key) && n.type==='Literal' && /^#[0-9a-f]{6}$/i.test(n.value),opaque);
    edits.push(patch(owner.record,n,value));
  } else if (mat && owner.record!==record) {
    const options=owner.record.node.arguments[0];
    requireProof(options?.type==='ObjectExpression','该材质没有可直接补充的选项对象');
    const start=options.start+owner.record.base+1;
    edits.push({file:owner.record.site.file,start,end:start,before:'',after:axis+':'+value+(options.properties.length?', ':'')});
  } else {
    const extra=projection?'\n'+symbol+'.updateProjectionMatrix();':'';
    edits.push(insert(record,assignment(symbol,key)+extra));
  }
  const roots=local?[record.key]:owner.owners.map(r=>r.key);
  const threeChange={key,value:v,sources:roots,scene:info.sceneSource,camera:!!info.camera,localClone:local,
    projection,lookAt:!!(info.camera && (component==='position'||component==='lookAt') &&
      references(record).some(ref=>ref.path[0]==='lookAt'))};
  if (threeChange.lookAt) {
    threeChange.target=axes.map(a=>key==='lookAt.'+a?v:literals(propertyWrites(record,'lookAt.'+a,module)));
    requireProof(threeChange.target.every(Number.isFinite),'无法确认原始摄影机朝向');
  }
  return {ok:true,scopeInfo,edits,layerId:ctx.layerId,label:'三维属性 · '+key,location:(n?owner.record.location(n):owner.record.site),
    runtimeIds:local?[ctx.layerId]:affectedObjects,response:{threeChange}};
}
function property(context) {
  try { return plan(context); }
  catch (error) { return {ok:false,reason:error.message}; }
}
function properties(context) {
  const {layerId,evidence}=context, {node}=evidence, info=node.three;
  const values={...info.values};
  const motion=require('./three-motion.cjs');
  const active=motion.tracks(context.files,context.frame).filter(t=>t.layerId===layerId);
  const properties=[];
  if (info.camera) {
    try {
      const {record,module}=source(context);
      for (const axis of axes) {
        const key='lookAt.'+axis;
        const value=literals(propertyWrites(record,key,module));
        if (value!=null) values[key]=value;
      }
    } catch { /* A dynamic orientation remains observable via its quaternion. */ }
  }
  for (const [key,number] of Object.entries(values)) {
    if (context.onlyKeys && !context.onlyKeys.has(key)) continue;
    const color=isColor(key),value=color?colorString(number):String(number);
    const test=property({...context,key,value});
    const shared=!!test.needsScopeConfirmation;
    const local=shared?property({...context,key,value,scope:'local'}):test;
    const global=shared && property({...context,key,value,scope:'global'});
    const modify=local.ok || !!global?.ok;
    const mechanism=shared?'sharedDefinition':modify?'staticLiteral':'mixedOrOpaque';
    const track=active.find(t=>t.propertyKey===key);
    const createTrack=!track && modify && motion.plan({...context,newTrack:true,propertyKey:key,
      action:'upsert',time:context.frame.time,value}).ok;
    const capabilities={modify,confirmShared:shared,persist:modify || !!track?.editable || createTrack,createTrack,
      runtime:false,editTrack:!!track?.editable,additiveTransform:false,firstValue:createTrack?value:undefined};
    properties.push({propertyKey:key,objectPermanentId:node.permanentId,instanceId:layerId,
      category:'three',currentValue:value,valueType:color?'color':'scalar',mechanism:track?'realKeyframes':mechanism,
      animationMechanism:track?.mechanism,keyframeTrackId:track?.id,sourceLocation:track?.sourceLocation??local.location??global?.location,
      scopeKind:test.scopeInfo?.scopeKind??'unmapped',affectedInstances:test.scopeInfo?.affectedObjects??[],
      canExpressionWrite:false,canDirectWrite:modify||!!track?.editable,capabilities,reason:track?track.reason:test.reason});
  }
  return {layerId,properties};
}
module.exports={source,normalize,property,properties,patch,insert,references,statement,propertyWrites};
