'use strict';
const test=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {threeProgram}=require('../runtime/engine/three.cjs');
const scene=fs.readFileSync(path.join(__dirname,'../../../Tests/Runtime/Three/studio.js'),'utf8');
const input={'index.html':'<script type=module src="studio.js"></script>','studio.js':scene};
test('observe actual Three consumers only in a runtime copy, without evaluating the module',()=>{
  assert.equal(threeProgram({'a.js':'const r=new Renderer();r.render(scene,lens);'}),undefined);
  const p=threeProgram(input);
  assert.deepEqual(Object.keys(p.files),['studio.js']);
  assert.equal(scene,input['studio.js']);
  assert.equal([...p.files['studio.js'].matchAll(/\.present\(/g)].length,2);
  assert.doesNotMatch(p.files['studio.js'],/requestAnimationFrame|new THREE\.WebGLRenderer.*new THREE\.WebGLRenderer/);
  const first=Object.values(p.sites).filter(site=>site.kind==='Mesh');
  assert.equal(first.length,4);
  const ids=Object.keys(p.sites);
  assert.deepEqual(ids,Object.keys(threeProgram({'studio.js':'\n// moved\n'+scene.replace('-1.75','-2.625')}).sites));
  assert.ok(first.every(site=>site.independent && scene.slice(site.start,site.end).startsWith('new THREE.Mesh')));
});
test('inline named imports preserve UTF-16 anchors, repeated factories do not confer independence',()=>{
  const source=`<!doctype html><p>🌙</p><script type="module">
   import {WebGLRenderer as R,Scene,Mesh,PerspectiveCamera as C} from 'three';
   const renderer=new R(), sky=new Scene(), perspective=new C();
   function add(){ const particle=new Mesh(); sky.add(particle); }
   add();
   renderer.render(sky,perspective);
   </script>`;
  const {sites,files}=threeProgram({'card.html':source});
  const mesh=Object.values(sites).find(site=>site.kind==='Mesh');
  assert.equal(source.slice(mesh.start,mesh.end),'new Mesh()');
  assert.equal(mesh.independent,false);
  assert.ok(files['card.html'].endsWith('</script>'));
  assert.equal((files['card.html'].match(/import \* as [\w$]+ from 'three'/g)??[]).length,1);
  assert.match(files['card.html'],/new R\(\),[\w$]+\)/);
  const parsed=files['card.html'].split('<script type="module">')[1].split('</script>')[0];
  require('../runtime/node_modules/acorn').parse(parsed,{ecmaVersion:'latest',sourceType:'module'});
  assert.equal(threeProgram({'app.js':"function make(THREE){const r=new THREE.WebGLRenderer();r.render(a,b)}"}),undefined);
});

const edit=require('../three-edits.cjs');
function context(symbol,key,value,text=scene) {
  const files={...input,'studio.js':text}, {sites}=threeProgram(files);
  const idOf=name=>Object.keys(sites).find(k=>sites[k].name===name);
  const byId=new Map();
  const frame={time:1.25,duration:10,byId,scope:{kind:'instance'}};
  const values={'position.x':-1.75,'position.y':0.25,'position.z':0.25,'rotation.x':0,'rotation.y':0.75,
      'rotation.z':0,'scale.x':1,'scale.y':1,'scale.z':1,near:.25,far:100,zoom:1,fov:40,intensity:3,
      'material.roughness':0.2,'material.color':0x5bcaed};
  for (const name of ['sun','moon','fleck','lens','orbit','key','rig']) {
    const mat=name==='sun'?'enamel':'ceramic';
    const source=idOf(name);
    const three={source,camera:name==='lens',sceneSource:idOf('orbit'),renderer:idOf('renderer'),symbol:name,values:{...values},
      materialSource:idOf(mat),material:mat,materialKind:'MeshStandardMaterial',kind:sites[source].kind,
      consumption:Object.keys(sites).find(k=>sites[k].kind==='render'),serial:1};
    byId.set(name,{id:name,permanentId:name,identityStability:'semantic',runtime:true,three});
  }
  return {files,frame,evidence:{node:byId.get(symbol)},layerId:symbol,key,value:String(value)};
}
test('translate only the independently mapped Three property using the same trial as inspection',()=>{
  for (const [owner,key,value,expected] of [
    ['sun','position.x',-2.5,'sun.position.set(-2.5,0.25,0.25);'],['sun','scale.y',1.4,'sun.scale.set(1,1.4,1);'],
    ['lens','fov',32,'new THREE.PerspectiveCamera(32,16/9,0.25,100)'],
    ['key','intensity',1.2,'new THREE.DirectionalLight(0xfff9cb, 1.2)'],
    ['sun','material.color','#a120be','color:0xa120be'],['lens','lookAt.y',1,'lens.lookAt(0, 1, 0)']]) {
    const c=context(owner,key,value);
    const result=edit.property(c);
    assert.equal(result.ok,true,result.reason);
    const next=require('../source-translator.cjs').applyRanges(scene,result.edits,'studio.js');
    assert.ok(next.includes(expected),next);
    const probe=edit.properties(c).properties.find(p=>p.propertyKey===key);
    assert.equal(probe.capabilities.modify,true);
    assert.equal(result.response.threeChange.key,key);
  }
  assert.equal(edit.property(context('moon','rotation.x',3)).ok,false);
  assert.equal(edit.property(context('lens','near',120)).ok,false);
  assert.equal(edit.property(context('sun','position.x',1,scene+'\nconst a=sun; a.position.x=5;')).ok,false);
  const w=context('sun','position.x',1);
  w.frame.scope={kind:'unbound'};
  assert.equal(edit.property(w).ok,false);
});
test('shared material consumers are explicit, local clone and reviewed global edits have different footprints',()=>{
  const c=context('moon','material.roughness',0.45);
  const proposal=edit.property(c);
  assert.equal(proposal.ok,false);
  assert.equal(proposal.needsScopeConfirmation,true);
  assert.deepEqual(proposal.scopeInfo.affectedObjects.sort(),['fleck','moon']);
  const global=edit.property({...c,scope:'global'});
  assert.equal(global.ok,true,global.reason);
  assert.equal(global.edits[0].before,'0.2');
  c.frame.byId.get('fleck').locked=true;
  assert.equal(edit.property({...c,scope:'global'}).ok,false);
  const local=edit.property({...c,scope:'local'});
  assert.equal(local.ok,true,local.reason);
  const patched=require('../source-translator.cjs').applyRanges(scene,local.edits,'studio.js');
  assert.ok(patched.includes('ceramic.clone()') && patched.includes('moon.material.roughness = 0.45'));
  const next=context('moon','material.roughness',0.35,patched);
  next.evidence.node.three.materialSource=null;
  next.evidence.node.three.material='independent';
  assert.equal(edit.property(next).edits[0].before,'0.45');
});

function active(time=1.25,text=scene) {
  const ctx=context('sun','rotation.y',0.5,text);
  const p=threeProgram(ctx.files);
  const key=name=>Object.keys(p.sites).find(k=>p.sites[k].name===name);
  const local=(time-0.25)*1.5;
  ctx.frame.time=time;
  ctx.evidence.node.three.mixers=[{method:'setTime',source:key('mixer'),time:local,input:local,scale:1,
    site:Object.keys(p.sites).find(k=>p.sites[k].kind==='setTime'),tracks:[
      {source:key('turn'),clip:key('flight'),duration:3,mode:2201,blend:2500,weight:1,speed:1,
        interp:2302,name:'.rotation[y]',times:[0,1.5,3],values:[0,0.75,2.5],time:(local%3+3)%3}
    ]}];
  return ctx;
}
test('Three mixer requires actual consumption, retains loop period and patches only scalar stop tokens',()=>{
  const motion=require('../three-motion.cjs');
  const c=active(3.25);
  const tracks=motion.tracks(c.files,c.frame);
  assert.equal(tracks.length,1);
  const track=tracks[0];
  assert.equal(track.phase.sourceTime,1.5);
  assert.equal(track.propertyKey,'rotation.y');
  assert.equal(track.editable,true,track.reason);
  assert.equal(edit.property({...c,key:'rotation.y'}).ok,false);
  const operation={...c,trackId:track.id,propertyKey:track.propertyKey,time:3.25,value:'1.125',action:'upsert'};
  const change=motion.plan(operation);
  assert.equal(change.ok,true,change.reason);
  const next=require('../source-translator.cjs').applyRanges(scene,change.edits,'studio.js');
  assert.equal(next,scene.replace('0,0.75,2.5','0,1.125,2.5'));
  assert.equal(motion.plan({...operation,action:'move',keyframeId:track.keyframes[1].id,time:4}).ok,false);
  c.evidence.node.three.mixers[0].tracks=[];
  assert.deepEqual(motion.tracks(c.files,c.frame),[]);
  assert.equal(motion.plan(operation).ok,false);
});

test('3D placement proves the actual renderer, clock and parent and creates independent ordinary source',()=>{
  const {plan}=require('../three-assets.cjs');
  const first={...context('rig'),parentId:'rig',layerId:'ring-3',entry:'index.html',start:0.125,end:4,
    x:1.5,z:-1,primitive:'box',width:1,height:2,depth:3};
  const result=plan(first);
  assert.equal(result.ok,true,result.reason);
  const next=require('../source-translator.cjs').applyRanges(scene,result.edits,'studio.js');
  const inserted=result.response.threeChange.insert;
  const name=threeProgram({'studio.js':next}).sites[inserted.source].name;
  assert.ok(next.includes('rig.add('+name+')') && next.includes('new THREE.BoxGeometry(1, 2, 3)'));
  assert.ok(next.includes(name+'.visible = time >= 0.125 && time < 4;'));
  assert.ok(!next.includes('motif'));
  assert.equal(plan({...first,end:10.001}).ok,false);
  assert.equal(plan({...first,...context('sun')}).ok,false);
  assert.equal(plan({...first,...context('rig',null,null,next)}).ok,false);
  assert.equal(plan({...first,sourcePath:'x'}).ok,false);
  assert.equal(plan({...first,...context('rig',null,null,scene.replace('window.__seek','window.unrelated'))}).ok,false);
});
test('3D model import requires the project loader, admits only explicit assets, and emits one typed load',()=>{
  const {plan}=require('../three-assets.cjs');
  const uri='assets/page.gltf';
  const model=Buffer.from(JSON.stringify({asset:{version:'2.0'},scenes:[{}]}));
  const settings={parentId:'orbit',layerId:'art-3',entry:'index.html',assetPath:uri,
    existingAssets:[uri],pending:new Map([[uri,model]]),start:1,end:5};
  assert.match(plan({...context('orbit'),...settings}).reason,/GLTFLoader/);
  const text="import { GLTFLoader as Load } from './lib/GLTFLoader.js';\n"+scene;
  const result=plan({...context('orbit',null,null,text),...settings});
  assert.equal(result.ok,true,result.reason);
  const next=require('../source-translator.cjs').applyRanges(text,result.edits,'studio.js');
  assert.equal(next.match(/new Load\(\)\.loadAsync\("\.\/assets\/page\.gltf"\)/g).length,1);
  assert.ok(next.includes('.scene);'));
  assert.equal(Object.values(threeProgram({'studio.js':next}).sites).filter(s=>s.kind==='GLTF').length,1);
  assert.ok(require('../asset-library.cjs').dependencySites('studio.js',next,'index.html').some(s=>s.name===uri));
});

test('visible is a placement only with one bound clock and render consumer, edits preserve creation and native clocks',()=>{
  const {discover,placementTrace}=require('../placement-source.cjs');
  const {planPlacement}=require('../placement-edits.cjs');
  const text=scene.replace('  mixer.setTime','  fleck.visible = time >= 1 && time < 4;\n  mixer.setTime');
  const client=context('fleck',null,null,text);
  client.evidence.node.three.visible=true;
  const file='index.html';
  const project=discover(client.files,file);
  assert.equal(project.length,1);
  const trace=placementTrace(client.files,file,'data-hint');
  assert.equal(trace.hooks.size,0);
  const old={...trace.projections[0],id:'a'.repeat(64)};
  assert.equal(old.threeSource,client.evidence.node.three.source);
  client.frame.intervals=[old];
  const request={files:client.files,frame:client.frame,entry:file,action:'move',delta:0.5,placementIds:[old.id]};
  const moved=planPlacement(request);
  assert.equal(moved.ok,true,moved.reason);
  assert.equal(require('../source-translator.cjs').applyRanges(text,moved.edits,'studio.js'),
    text.replace('time >= 1 && time < 4','time >= 1.5 && time < 4.5'));
  assert.equal(planPlacement({...request,action:'split',at:2}).ok,false);
  client.frame.byId.delete('fleck');
  assert.equal(planPlacement(request).ok,false);
  for (const other of [text.replace('window.__seek','window.paused'),text+'\nfleck.visible=false;',
       text.replace('fleck.visible =','if (time>3) fleck.visible =')]) {
    assert.deepEqual(discover({...input,'studio.js':other},file),[]);
  }
});

test('three curves carry the observed repeat branch and actual smooth endpoint conditions',()=>{
  const motion=require('../three-motion.cjs');
  const c=active(3.25), effect=c.evidence.node.three.mixers[0].tracks[0];
  effect.endingStart=2402;
  effect.endingEnd=2402;
  let t=motion.tracks(c.files,c.frame)[0];
  assert.deepEqual(t.phase,{time:3.25,sourceTime:1.5,rate:1.5,period:3});
  const stops=t.keyframes;
  assert.equal(stops[0].outEase.speed,0);
  assert.equal(stops[1].inEase.speed,(0.5+1.75/1.5)/2);
  assert.equal(stops[2].inEase.speed,0);
  effect.values=[0,0.6,1.5];
  effect.endingStart=2400;
  t=motion.tracks(c.files,c.frame)[0];
  assert.equal(t.editable,false);
  assert.equal(t.phase.rate,undefined);
  assert.equal(t.keyframes[0].outEase.speed,0.6/1.5);
  const ambiguous=active();
  ambiguous.evidence.node.three.warning='stale camera';
  assert.equal(edit.property({...ambiguous,key:'position.x',value:1}).ok,false);
  assert.equal(motion.tracks(ambiguous.files,ambiguous.frame).some(t=>t.editable),false);
});

test('model thumbnails use only the project modules and the admitted model, never the author entry',()=>{
  const {preview}=require('../asset-library.cjs');
  const files={...input,'studio.js':"import {GLTFLoader} from './lib/loaders/GLTFLoader.js';\n"+scene,
    'lib/three.module.min.js':"export * from './core.js'",'lib/core.js':'export const revision=180;',
    'lib/loaders/GLTFLoader.js':"import '../core.js'; export class GLTFLoader {}",
    'other.js':"throw new Error('unrelated');"};
  const name='model.gltf',pending=new Map([[name,Buffer.from('{"asset":{"version":"2.0"},"scenes":[{}]}')]]);
  const c={files,entry:'index.html',assetPath:name,pending};
  const result=preview(c);
  assert.equal(result.assetPath,name);
  assert.deepEqual(Object.keys(result.files).sort(),[result.entry,'lib/three.module.min.js','lib/core.js','lib/loaders/GLTFLoader.js'].sort());
  assert.match(result.files[result.entry],/GLTFLoader/);
  assert.equal(result.files['studio.js'],undefined);
  assert.throws(()=>preview({...c,files:input}),/GLTFLoader/);
  assert.throws(()=>preview({...c,files:{...files,'lib/core.js':"import '../studio.js'"}}),/入口/);
});

test('library use navigates to the actual 3D owner and its independent time range',()=>{
  const {catalog}=require('../asset-library.cjs');
  const source=scene.replace('function draw(time) {',`
    const brush=await new THREE.TextureLoader().loadAsync('./brush.png');
    const print=new THREE.MeshBasicMaterial({map:brush});
    const card=new THREE.Mesh(shape,print);
    rig.add(card);
    function draw(time) {
      card.visible=time>=2 && time<5;`);
  const files={...input,'studio.js':source};
  const uses=catalog({entry:'index.html',files,existingAssets:['brush.png']}).items.find(i=>i.path==='brush.png').uses;
  const {sites}=threeProgram(files);
  assert.equal(uses.length,1);
  assert.equal(sites[uses[0].threeSource]?.name,'card');
  assert.equal(uses[0].time,2);
});

test('unobserved Three consumers cannot silently inherit a property edit',()=>{
  const unsafe=[
    scene.replace('const sun =','export const sun ='),
    scene+'\nexport {sun as bright};',
    scene+'\nfunction later() { moon.position.x = sun.position.x * 2; }',
    scene+'\nfunction later() { moon.position.copy(sun.position); }',
    scene+'\nfunction later() { const key="rotation"; sun[key].x=2; }'
  ];
  for (const text of unsafe) {
    const trial=edit.property(context('sun','position.x',1,text));
    assert.equal(trial.ok,false,text.slice(-74));
  }
  for (const expression of [
    'export {enamel};','export {sun};', 'function later(){ return new THREE.Mesh(shape,sun.material) }',
    'const paint = sun.material;','const shadow = new THREE.Mesh(shape,enamel.clone());',
    'function later(){ moon.material.roughness = sun.material.roughness; }'
  ]) {
    const c=context('sun','material.roughness',0.72,scene+'\n'+expression);
    assert.equal(edit.property(c).ok,false,expression);
    assert.equal(edit.property({...c,scope:'global'}).ok,false,expression);
  }
  const novel=context('sun','position.x',1,scene+'\nfunction later() { moon.rotation.x = sun.scale.x; }');
  assert.equal(edit.property(novel).ok,true);
});

test('edits to a material after a local copy account for inherited fields on the copy',()=>{
  const local=edit.property({...context('moon','material.color','#67ac3f'),scope:'local'});
  const text=require('../source-translator.cjs').applyRanges(scene,local.edits,'studio.js');
  const c=context('fleck','material.roughness',0.8,text);
  c.frame.byId.delete('moon');
  assert.equal(edit.property(c).ok,false);
  assert.equal(edit.property({...c,scope:'global'}).ok,false);
  const fresh=edit.property({...c,scope:'local'});
  assert.equal(fresh.ok,true,fresh.reason);
  const next=require('../source-translator.cjs').applyRanges(text,fresh.edits,'studio.js');
  assert.ok(next.includes('fleck.material.roughness = 0.8;') && next.includes('roughness:0.2'));
});

test('observed mixer and current phase cannot authorize unreachable aliases or extra scheduled consumers',()=>{
  const api=require('../three-motion.cjs');
  for (const text of [
    scene+'\nexport {flight};',scene.replace('const turn =','export const turn ='),
    scene+'\nexport {action};',scene+'\nfunction change() {action.startAt(1.7);}',
    scene+'\nfunction later(){mixer.clipAction(flight,moon).play();}',
    scene+'\nfunction later(){mixer.update(1/30);}',
    scene+'\nfunction later(){mixer.getRoot().rotation.y=3;}',
    scene.replace('action.play();','action.play(); if (false) action.setLoop(THREE.LoopOnce);'),
    scene.replace('THREE.InterpolateSmooth','custom.InterpolateSmooth')
  ]) {
    const c=active(3.25,text),tracks=api.tracks(c.files,c.frame);
    assert.equal(tracks.length,1);
    assert.equal(tracks[0].editable,false,text.slice(-70));
  }
  const c=active(3.25,scene.replace('const action = mixer.clipAction(flight);\naction.play();','mixer.clipAction(flight).play();'));
  assert.equal(api.tracks(c.files,c.frame)[0].editable,true);
});

test('reserved and shadowed names yield valid isolated ES module geometry declarations',()=>{
  const {plan}=require('../three-assets.cjs');
  for (const layerId of ['break','true','function','interface','arguments','rig','class','null','extends','env-8']) {
    const result=plan({...context('rig'),parentId:'rig',layerId:'slot-'+layerId,entry:'index.html',start:0.125,end:4,
      primitive:'box'});
    assert.equal(result.ok,true,result.reason);
    const raw=plan({...context('rig'),parentId:'rig',layerId,entry:'index.html',start:0.125,end:4,primitive:'box'});
    if (layerId==='rig') { assert.equal(raw.ok,false);continue; }
    assert.equal(raw.ok,true,raw.reason);
    const next=require('../source-translator.cjs').applyRanges(scene,raw.edits,'studio.js');
    require('../runtime/node_modules/acorn').parse(next,{ecmaVersion:'latest',sourceType:'module'});
  }
});

test('named imports support animation and geometry in the same module without another Three instance',()=>{
  const names=[...new Set([...scene.matchAll(/THREE\.(\w+)/g)].map(m=>m[1]))];
  const author=scene.replace('* as THREE','{'+names.join(', ')+'}').replaceAll('THREE.','');
  const c=context('rig',null,null,author);
  const {plan}=require('../three-assets.cjs');
  const {applyRanges}=require('../source-translator.cjs');
  const geometry=plan({...c,parentId:'rig',layerId:'orb',start:1,end:3,primitive:'sphere'});
  assert.equal(geometry.ok,true,geometry.reason);
  const first=applyRanges(author,geometry.edits,'studio.js');
  assert.equal(first.match(/import \* as /g)?.length,1);
  assert.equal(first.match(/\.\/lib\/three\.module\.min\.js/g)?.length,2);
  assert.ok(first.includes('new Scene()'));
  const c2=context('lens',null,null,first);
  const motion=require('../three-motion.cjs');
  const second=motion.plan({...c2,newTrack:true,action:'upsert',time:1.25,propertyKey:'position.y',value:2.75});
  assert.equal(second.ok,true,second.reason);
  const next=applyRanges(first,second.edits,'studio.js');
  assert.equal(next.match(/import \* as /g)?.length,1);
  assert.equal(next.match(/\.\/lib\/three\.module\.min\.js/g)?.length,2);
  assert.match(next,/\.NumberKeyframeTrack\("\.position\[y\]"/);
  const edit=active(1.25,author), track=motion.tracks(edit.files,edit.frame)[0];
  const res=motion.plan({...edit,propertyKey:track.propertyKey,trackId:track.id,action:'setInterpolation',outInterp:'linear'});
  assert.equal(res.ok,true,res.reason);
  const text=applyRanges(author,res.edits,'studio.js');
  assert.match(text,/2\.5\], [a-zA-Z_]\w*\.InterpolateLinear\);/);
  assert.ok(threeProgram({'studio.js':text}));
});

test('a missing native clip and unsupported objects still retain their original return values',()=>{
  const window={};
  const observer=fs.readFileSync(path.join(__dirname,'../runtime/engine/three-observer.js'),'utf8');
  require('node:vm').runInNewContext(observer,{window,crypto:require('node:crypto').webcrypto});
  const api=window[Symbol.for('motif.scene.three')];
  assert.equal(api.action(null),null);
  const opaque={get scene(){throw Error('unexpected adapter read');}};
  assert.equal(api.mark('unknown',opaque,{}),opaque);
  assert.equal(api.action(opaque),opaque);
  let calls=0;
  const renderer={render(){calls++;return 42;},get domElement(){throw Error('not a standard renderer');}};
  assert.equal(api.present('consumer',renderer,{},{}),42);
  assert.equal(calls,1);
  const original=new Error('author failure');
  assert.throws(()=>api.present('consumer',{render(){throw original}},null,null),e=>e===original);
});

test('clones made before a later render inherit both transforms and material values',()=>{
  for (const reuse of ['sun.clone()', 'rig.clone()', 'orbit.clone()', 'new THREE.Mesh().copy(sun)',
                       "rig['clone']()", 'sun[method]()', 'sun.material.clone()']) {
    const text=scene+`\nconst spare=${reuse};night.add(spare);`;
    for (const [key,value] of [['position.x',-2],['material.color','#ffd900']]) {
      if (reuse.includes('material') && key==='position.x') continue;
      const change=edit.property(context('sun',key,value,text));
      assert.equal(change.ok,false,`${reuse} changed ${key}`);
    }
    if (!reuse.includes('rig') && !reuse.includes('orbit')) {
      assert.equal(edit.property(context('moon','position.x',1.8,text)).ok,true);
    }
  }
});

test('a long native clip keeps individually representable source times at subframe distances',()=>{
  const motion=require('../three-motion.cjs');
  const text=scene.replace('(time - 0.25) * 1.5','time').replace('[0,1.5,3]','[0,1800,2100]')
    .replace('Clip("Turn", 3','Clip("Turn", 2100').replace('InterpolateSmooth','InterpolateDiscrete');
  const time=1800+1/60, c=active(time,text);
  c.frame.duration=2200;
  const mixer=c.evidence.node.three.mixers[0];
  mixer.time=mixer.input=time;
  Object.assign(mixer.tracks[0],{duration:2100,times:[0,1800,2100],interp:2300,time});
  const [track]=motion.tracks(c.files,c.frame);
  const request={...c,trackId:track.id,propertyKey:track.propertyKey,time,value:'1.125',action:'upsert'};
  const change=motion.plan(request);
  assert.equal(change.ok,true,change.reason);
  const next=require('../source-translator.cjs').applyRanges(text,change.edits,'studio.js');
  assert.match(next,/\[0,1800,1800\.016\d+, 2100\], \[0,0\.75,1\.125, 2\.5\]/);
  const inserted=change.response.threeChange.motion.times[2];
  assert.ok(Math.fround(inserted)<=time && time-inserted<2**-13,'held value must appear at the requested frame');
  mixer.time=mixer.input=mixer.tracks[0].time=c.frame.time=1800.00001;
  assert.equal(motion.plan({...request,time:c.frame.time}).ok,false,'a colliding float must not overwrite an adjacent key');
  mixer.time=mixer.input=mixer.tracks[0].time=c.frame.time=time;
  assert.equal(motion.plan({...request,time:1800}).ok,false,'stale playhead');
});
