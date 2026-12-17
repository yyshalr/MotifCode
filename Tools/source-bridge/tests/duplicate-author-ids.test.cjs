'use strict';

const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
const {spawn}=require('node:child_process');
const readline=require('node:readline');
const {analyze,authorIdConflict}=require('../runtime/engine/model.cjs');

const svg=body=>'<svg xmlns="http://www.w3.org/2000/svg">'+body+'</svg>';
const drawing=svg('<path id="dup" d="M1 2"/><path id="dup" d="M3 4"/>');

async function bridge(t,entry,files) {
  const tmp=fs.mkdtempSync(path.join(os.tmpdir(),'motif-author-ids-'));
  const root=path.join(tmp,'project');
  fs.mkdirSync(root);
  for (const [file,text] of Object.entries(files)) fs.writeFileSync(path.join(root,file),text);
  const child=spawn(process.execPath,[require.resolve('../bridge.cjs')],{stdio:['pipe','pipe','inherit']});
  const closed=new Promise(resolve=>child.once('close',resolve));
  const lines=readline.createInterface({input:child.stdout})[Symbol.asyncIterator]();
  t.after(async()=>{
    child.stdin.end();
    await closed;
    fs.rmSync(tmp,{recursive:true,force:true});
  });
  let id=0;
  async function send(method,params={}) {
    child.stdin.write(JSON.stringify({id:++id,method,params})+'\n');
    const reply=JSON.parse((await lines.next()).value);
    assert.equal(reply.id,id);
    assert.equal(reply.error,undefined,reply.error?.message);
    return reply;
  }
  const call=async(method,params)=>(await send(method,params)).result;
  const open=async(validateEdits=true)=>{
    const opened=await call('project.open',{path:root,entry,appData:path.join(tmp,'app-data'),validateEdits});
    assert.equal(opened.error,null,opened.error?.message);
    return opened;
  };
  const accepted=async(method,params)=>{
    const {result,candidate}=await send(method,params);
    assert.ok(result.applied,result.reason);
    assert.deepEqual(await call('transaction.resolve',{token:candidate.token,accept:true}),{accepted:true});
    return candidate;
  };
  async function bind() {
    const {revision,originTable}=await call('project.traceDraft');
    const paths=originTable.filter(o=>o.tag==='path' && o.file===entry);
    assert.equal(paths.length,2);
    const nodes=paths.map((o,i)=>({id:'runtime'+i,tag:'path',permanentId:o.stableKey,domId:o.idAttr,
      elementPath:[i],runtime:true,origin:{revision,index:o.index}}));
    const index=originTable.find(o=>o.tag==='svg' && o.file===entry).index;
    assert.deepEqual(await call('project.bindFrame',{time:0,revision,nodes,root:{revision,index}}),{instances:[]});
  }
  return {send,call,open,accepted,bind,read:file=>fs.readFileSync(path.join(root,file),'utf8')};
}

for (const entry of ['art.svg','index.html']) {
  test(entry+' edits the observed second path through history and save without selecting by duplicate ID',async t=>{
    const source=entry==='art.svg'?drawing:drawing+'<img src="tile.svg"><img src="tile.svg">';
    const tile=svg('<path id="dup" d="M5 6"/>');
    const {open,bind,call,accepted,read}=await bridge(t,entry,{[entry]:source,'tile.svg':tile});
    await open(false);
    const pathD='M20 30L40 50';
    const unresolved=await call('vector.replacePath',{objectId:'dup',pathD});
    assert.equal(unresolved.applied,false);
    assert.equal((await call('project.diff')).dirty,false);
    const {model}=await open();
    assert.equal(model.objects.filter(o=>o.file===entry).length,2);
    assert.ok(!model.objects.some(o=>o.id==='dup'));
    await bind();
    const changed=source.replace('M3 4',pathD);
    const candidate=await accepted('vector.replacePath',{objectId:'runtime1',pathD});
    assert.deepEqual(candidate.validation.checks[0],{elementPath:[1],tag:'path',time:0,values:{d:pathD}});
    assert.equal(candidate.files[entry],changed);
    assert.equal((await accepted('history.undo')).files[entry],source);
    assert.equal((await accepted('history.redo')).files[entry],changed);
    assert.equal(read(entry),source);
    const prepared=await call('project.prepareSave');
    assert.ok((await call('project.save',{validationToken:prepared.token})).saved);
    assert.equal((await open()).files[entry],changed);
    assert.equal(read('tile.svg'),tile);
  });
}

test('new duplicate or invalid DOM IDs are rejected locally without invalidating the next bound edit',async t=>{
  const entry='index.html';
  const files={[entry]:drawing+'<img src="tile.svg"><img src="tile.svg">','tile.svg':svg('<g id="external"/>')};
  const {open,bind,send,accepted,call}=await bridge(t,entry,files);
  await open();
  await bind();
  for (const [id,reason] of [['dup',/重复/],['bad name',/无效/]]) {
    const {result,candidate}=await send('layer.create',{layerId:'new',tag:'rect',attributes:{id}});
    assert.equal(result.applied,false);
    assert.equal(candidate,undefined);
    assert.match(result.reason,reason);
    assert.equal((await call('project.diff')).dirty,false);
  }
  const created=await accepted('layer.create',{layerId:'external',tag:'circle'});
  assert.match(created.files[entry],/<circle id="external"/);
  assert.equal(created.files['tile.svg'],files['tile.svg']);
});

for (const name of ['id','data-motion-id']) test('inline styles stay local with duplicate '+name,()=>{
  const entry='art.svg';
  const selector=name==='id'?'#dup':'[data-motion-id="dup"]';
  const source=svg('<path '+name+'="dup" opacity=".2" style="fill:#123456"/>'+
    '<path '+name+'="dup" opacity=".7" style="fill:#654321"/><style>'+selector+'{stroke:#333}</style>');
  const model=analyze({[entry]:source},{entry});
  assert.deepEqual(model.objects.filter(o=>o.id==='dup'),[]);
  assert.deepEqual(model.properties.filter(p=>p.id===entry+'@attr/dup/opacity'),[]);
  assert.equal(new Set(model.objects.map(o=>o.id)).size,2);
  for (const [opacity,fill] of [['.2','#123456'],['.7','#654321']]) {
    const offset=source.indexOf(opacity);
    const objects=model.objects.filter(o=>o.file===entry && o.start<=offset && o.end>offset);
    assert.equal(objects.length,1);
    const properties=model.properties.filter(p=>p.targets.includes(objects[0].id));
    assert.deepEqual(properties.map(p=>p.value),[opacity,fill,'#333']);
    assert.deepEqual(properties[1].targets,[objects[0].id]);
  }
});

test('optional annotations and parameter hints cannot veto native edits or silently select the first label',async t=>{
  const entry='index.html';
  const source=drawing+'<div id="box" data-motion-id="非规范 名字"></div>'+
    '<style>#box{/* @motion paint */color:#123456;/* @motion other */opacity:.5}'+
    '#dup{/* @motion other */opacity:.7}</style>'+
    '<script>const shalrMotion={version:1,parameters:{bad:{type:"number"},'+
    'ambiguous:{type:"number",min:0,max:1,unit:"",targets:["dup"],value:0.6},'+
    'amount:{type:"number",min:0,max:1,unit:"",targets:["box"],value:0.4}}}</script>';
  const {open,accepted}=await bridge(t,entry,{[entry]:source});
  const {model}=await open();
  assert.ok(!model.properties.some(p=>p.id==='amount' || p.kind==='parameter'),
    'an unused parameter declaration does not establish a property binding');
  assert.ok(!model.properties.some(p=>['other','bad','ambiguous'].includes(p.id)));
  assert.equal(model.properties.filter(p=>p.name==='opacity').length,2);
  const paint=model.properties.find(p=>p.id==='paint');
  const changed=await accepted('edit.literal',{file:entry,start:paint.start,end:paint.end,
    expected:paint.value,replacement:'#abcdef'});
  assert.equal(changed.files[entry],source.replace('#123456','#abcdef'));
});

test('document conflicts compare decoded ID values, ignoring strings, comments and legacy hints',()=>{
  const source='<div id="a"></div><div id="a"></div><div id="old label"></div><script>const x=1;</script>';
  const check=extra=>authorIdConflict({'a.html':source},{'a.html':source+extra});
  assert.match(check('<div id="&#97;"></div>'),/重复/);
  assert.match(check('<div id=""></div>'),/无效/);
  assert.equal(check('<!-- <div id="a"/> --><div data-motion-id="a" id="轨迹:2"></div>'+
    '<script>const x2=`<div id="a"></div>`;</script>'),null);
});

test('shared CSS and JS selectors retain all local owners without targeting an external SVG',()=>{
  const entry='index.html';
  const source=drawing+'<img src="tile.svg"><img src="tile.svg">'+
    '<style>#dup{animation:fade 2s linear}@keyframes fade{from{/* @motion stop */opacity:.1}'+
    'to{/* @motion stop */opacity:.8}}</style><script>gsap.to("#dup",{opacity:0.5})</script>';
  const model=analyze({[entry]:source,'tile.svg':svg('<path id="dup"/>')},{entry});
  const local=model.objects.filter(o=>o.file===entry).map(o=>o.id);
  assert.equal(local.length,2);
  assert.equal(model.objects.filter(o=>o.id==='tile.svg#dup').length,1);
  const tween=model.properties.find(p=>p.name==='gsap.opacity');
  assert.equal(tween.objectId,undefined);
  assert.deepEqual(tween.targets,local);
  const ids=model.animations[0].keyframes.flatMap(f=>f.properties);
  assert.equal(new Set(ids).size,2);
  for (const propertyId of ids) {
    const properties=model.properties.filter(p=>p.id===propertyId);
    assert.equal(properties.length,1);
    assert.deepEqual(properties[0].targets,local);
  }
});
