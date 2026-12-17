'use strict';
const {command}=require('../operation-planner.cjs');
const {inspectLayerProperties}=require('../operation-planner.cjs');

const {test} = require('node:test');
const assert = require('node:assert/strict');
const acorn = require('../runtime/node_modules/acorn');
const postcss = require('../runtime/node_modules/postcss');
const {applyRanges} = require('../source-translator.cjs');
const {traceDocument,bindFrame} = require('../frame-evidence.cjs');
const {inspectAnimations}=require('../frame-evidence.cjs');
const {planEditAnimationKeyframe}=require('../operation-planner.cjs');
require('../layer-ops.cjs').setTemplateParser(acorn);

function bound(files,entry,tag,index=0,runtimeAnimations=[]) {
  const snapshot = {files:{...files},originTable:[]};
  traceDocument(snapshot,entry,'data-trace');
  const session = {project:{entry,workspace:{files,revision:'a'}},originTable:snapshot.originTable};
  const origin = snapshot.originTable.filter(o=>o.tag===tag)[index];
  const node = {id:'anonymous',permanentId:'stable',tag,runtime:true,runtimeAnimations,
    origin:{index:origin.index,revision:'a'}};
  bindFrame(session,{revision:'a',nodes:[node],time:2.5});
  const context = {files,entry,frame:session.frame,acorn,postcss};
  const payload = command(session,'animation.editKeyframe',{layerId:node.id,permanentId:node.permanentId});
  const animations = inspectAnimations(context);
  const props = inspectLayerProperties({...context,...payload,animations,computedStyles:{opacity:'1'}});
  function edit(params) {
    return planEditAnimationKeyframe({...context,payload:{...payload,frame:session.frame,...params}});
  }
  return {tracks:animations.tracks,properties:props.properties,edit};
}
function patch(files,plan) {
  assert.equal(plan.ok,true,plan.reason);
  const updated = {...files};
  for (const file of new Set(plan.edits.map(edit=>edit.file)))
    updated[file] = applyRanges(files[file],plan.edits.filter(edit=>edit.file===file),file);
  return updated;
}

for (const entry of ['art.svg','index.html']) {
  test(entry+' writes exactly one authored stop at the playhead and binds the correct anonymous sibling',()=>{
    let files = {[entry]:'<svg xmlns="http://www.w3.org/2000/svg"><g id="parent"><rect x="1"/><rect x="2"/></g></svg>'};
    const read = ()=>bound(files,entry,'rect',1);
    const edit = opts=>{files=patch(files,read().edit({propertyKey:'opacity',...opts}));};
    assert.equal(read().tracks.length,0);
    assert.equal(read().properties.find(p=>p.propertyKey==='opacity').capabilities.createTrack,true);
    edit({time:2.5,value:'0.5'});
    assert.match(files[entry],/<rect x="1"\/><rect x="2">/);
    assert.doesNotMatch(files[entry],/keyTimes=|values="[^"]*;|data-trace/);
    const [first] = read().tracks;
    assert.equal(first.layerId,'anonymous');
    assert.deepEqual(first.keyframes.map(k=>[k.time/254016000000,k.value.value]),[[2.5,0.5]]);
    const caps = read().properties.find(p=>p.propertyKey==='opacity').capabilities;
    assert.equal(caps.createTrack,false);
    assert.equal(caps.editTrack,true);
    edit({time:3.5,value:1});
    edit({time:1.5,value:0});
    assert.match(files[entry],/keyTimes="0;0.5;1"/);
    assert.deepEqual(read().tracks[0].keyframes.map(k=>k.time/254016000000),[1.5,2.5,3.5]);
    edit({action:'delete',keyframeIds:read().tracks[0].keyframes.map(k=>k.id)});
    assert.equal(read().tracks.length,0);
    assert.doesNotMatch(files[entry],/<animate/);
  });
}

test('additive transform SMIL keeps the static transform and accepts only one consistent SVG operation',()=>{
  const entry = 'art.svg';
  let files = {[entry]:'<svg xmlns="http://www.w3.org/2000/svg"><circle r="5" transform="scale(2)"/></svg>'};
  const read = ()=>bound(files,entry,'circle');
  const edit = (time,value)=>read().edit({propertyKey:'transform',time,value});
  files = patch(files,edit(0.4,'translate(0,0)'));
  assert.match(files[entry],/transform="scale\(2\)"/);
  assert.match(files[entry],/<animateTransform attributeName="transform" type="translate" additive="sum" values="0 0" begin="0.4s"/);
  files = patch(files,edit(1.4,'translate(12 -7)'));
  assert.equal(read().tracks.length,1);
  assert.equal(read().tracks[0].propertyKey,'transform');
  assert.deepEqual(read().tracks[0].keyframes.map(k=>k.value.value),['translate(0 0)','translate(12 -7)']);
  assert.equal(edit(2,'rotate(90)').ok,false);
  assert.equal(edit(2,'translate(20 0) scale(1)').ok,false);
});

test('entry-clock JS overlays interpolate matching SVG transform lists, preserving the source motion',async()=>{
  const entry = 'index.mjs';
  let files = {[entry]:'export function frameSVG(sec){return `<svg><path transform="translate(${sec} 0)"/></svg>`}'};
  function edit(time,value) {
    const offset = files[entry].indexOf('<path transform=');
    const binding = {file:entry,start:offset,end:files[entry].indexOf('/>',offset)+2,quote:'`',kind:'tag',tag:'path',canAnimate:true};
    files = patch(files,planEditAnimationKeyframe({files,entry,acorn,payload:{evidence:{binding},
      propertyKey:'transform',layerId:'anonymous',time,value}}));
  }
  edit(1,'translate(0 10) rotate(-5) scale(1) matrix(1,0,0,1,0,0)');
  edit(3,'translate(10,0) rotate(15) scale(2) matrix(1 0 0 1 4 8)');
  const {frameSVG} = await import('data:text/javascript,'+encodeURIComponent(files[entry]));
  assert.equal(frameSVG(2),'<svg><path transform="translate(5 5) rotate(5) scale(1.5) matrix(1 0 0 1 2 4) translate(2 0)"/></svg>');
});

const native = {
  'index.html':`<!doctype html><style>
   .pulse { animation: 2s linear 0.5s both fade; }
   @keyframes fade { from { opacity: 0.2; } to { opacity: 0.8; } }
   </style><svg xmlns="http://www.w3.org/2000/svg">
   <circle class="pulse" r="12"/><path class="swipe" d="M100 10H120V30H100Z"/></svg>
   <script>document.querySelector('.swipe').animate([{opacity:0.8},{opacity:0.4}],{duration:4000,fill:'both'});</script>`
};
const effect = (kind,name,duration,delay,...values)=>({kind,name,computedTiming:{duration,delay},
  keyframes:values.map((value,i)=>({computedOffset:i/(values.length-1),properties:{opacity:String(value)}}))});

test('WebKit CSSAnimation evidence binds class targets and carries native delay into the edit plan',()=>{
  const read = files=>bound(files,'index.html','circle',0,[effect('CSSAnimation','fade',2000,500,.2,.8)]);
  const first = read(native);
  const track = first.tracks.find(t=>t.layerId==='anonymous' && t.mechanism==='cssKeyframes');
  assert.ok(track?.editable);
  assert.deepEqual(track.keyframes.map(k=>k.time/254016000000),[.5,2.5]);
  const files = patch(native,first.edit({propertyKey:'opacity',mechanism:track.mechanism,sourceLocation:track.sourceLocation,
    action:'upsert',time:1.5,value:.6}));
  assert.match(files['index.html'],/50%\s*\{\s*opacity:\s*0.6/);
  assert.doesNotMatch(files['index.html'],/<animate/);
  assert.deepEqual(read(files).tracks.find(t=>t.layerId==='anonymous').keyframes.map(k=>k.time/254016000000),[.5,1.5,2.5]);
});

test('WAAPI links the exact querySelector target and its literal array, never another element with the same timing',()=>{
  const observed = effect('Animation',null,4000,0,.8,.4);
  const read = (files,tag='path')=>bound(files,'index.html',tag,0,[observed]);
  const first = read(native);
  const track = first.tracks.find(t=>t.layerId==='anonymous' && t.mechanism==='waapi');
  assert.ok(track?.editable);
  assert.deepEqual(track.keyframes.map(k=>k.time/254016000000),[0,4]);
  assert.equal(read(native,'circle').tracks.some(t=>t.layerId==='anonymous' && t.mechanism==='waapi'),false);
  const files = patch(native,first.edit({propertyKey:'opacity',mechanism:track.mechanism,sourceLocation:track.sourceLocation,
    action:'update',keyframeId:track.keyframes[1].id,value:.5}));
  assert.equal(files['index.html'],native['index.html'].replace('{opacity:0.4}','{opacity:0.5}'));
  assert.doesNotMatch(files['index.html'],/<animate/);
});

test('a runtime-only effect describes procedural animation and never manufactures a source track',()=>{
  const files = {'index.html':'<svg><circle r="3"/></svg>'};
  const result = bound(files,'index.html','circle',0,[effect('Animation',null,1000,0,0,1)]);
  assert.equal(result.tracks.length,0);
  const property = result.properties.find(p=>p.propertyKey==='opacity');
  assert.equal(property.animationMechanism,'waapi');
  assert.equal(property.capabilities.editTrack,false);
  assert.equal(property.capabilities.runtime,true);
});

test('shared CSS definitions require an explicit global edit while keeping their real tracks',()=>{
  const files = {'index.html':'<style>.a{animation:pulse 1s linear}@keyframes pulse{from{opacity:0}to{opacity:1}}</style><svg><rect class="a"/><rect class="a"/></svg>'};
  const observed = effect('CSSAnimation','pulse',1000,0,0,1);
  const nodes = ['left','right'].map(id=>({id,runtime:true,runtimeAnimations:[observed]}));
  const frame = {byId:new Map(nodes.map(n=>[n.id,n]))};
  const {tracks} = inspectAnimations({files,entry:'index.html',frame,acorn});
  assert.equal(tracks.length,2);
  assert.ok(tracks.every(t=>t.shared && t.editable));
  const edit = scope=>planEditAnimationKeyframe({files,entry:'index.html',acorn,postcss,payload:{
    frame,layerId:'left',propertyKey:'opacity',time:.5,value:.75,scope,mechanism:'cssKeyframes'}});
  assert.equal(edit().needsScopeConfirmation,true);
  assert.match(patch(files,edit('global'))['index.html'],/50%\s*\{\s*opacity:\s*0.75/);
});

function jsCurrent(files,tag,ordinal,id,permanentId) {
  const entry='index.mjs';
  const snapshot = require('../runtime/poc/origin-tracer.cjs').instrumentSnapshotFiles(files,'data-trace');
  const session = {project:{entry,workspace:{files,revision:'b'}},originTable:snapshot.originTable};
  const origin = snapshot.originTable.filter(o=>o.tag===tag)[ordinal];
  const node = {id,permanentId,tag,runtime:true,origin:{index:origin.index,revision:'b'}};
  bindFrame(session,{revision:'b',nodes:[node],time:2.5});
  const context = {files,entry,frame:session.frame,acorn,postcss};
  const payload = command(session,'animation.editKeyframe',{layerId:id,permanentId});
  const tracks = inspectAnimations(context).tracks.filter(t=>t.layerId===id);
  const edit = opts=>planEditAnimationKeyframe({...context,payload:{
    ...payload,frame:session.frame,propertyKey:'opacity',time:2.5,value:.4,...opts}});
  return {tracks,edit};
}

test('two JS branches can reuse an authored name without sharing keyframes or overwriting static base values',async()=>{
  const entry = 'index.mjs';
  const original = 'export function frameSVG(sec){if(sec<4)return `<svg><rect id="slot" opacity=".7"/></svg>`;return `<svg><rect id="slot"/></svg>`}';
  let files = {[entry]:original};
  const branch = n=>jsCurrent(files,'rect',n,'slot',n ? 'second' : 'first');
  files = patch(files,branch(0).edit({time:2,value:.3}));
  assert.equal(branch(1).tracks.length,0);
  files = patch(files,branch(1).edit({time:5,value:.6}));
  assert.equal(branch(0).tracks.length,1);
  assert.equal(branch(1).tracks.length,1);
  const output = await import('data:text/javascript,'+encodeURIComponent(files[entry]));
  assert.match(output.frameSVG(2),/opacity="0.3"/);
  assert.match(output.frameSVG(6),/opacity="0.6"/);
  for (const n of [0,1]) {
    const current = branch(n);
    files = patch(files,current.edit({action:'delete',keyframeId:current.tracks[0].keyframes[0].id}));
  }
  assert.equal(files[entry].trim(),original);
});

test('anonymous JS keyframes rebind through their executable source reference after losing sidecar state',()=>{
  let files = {'index.mjs':'export const frameSVG=now=>`<svg><circle opacity="${now / 8}"/></svg>`'};
  const read = uid=>jsCurrent(files,'circle',0,'layer:'+uid,uid);
  files = patch(files,read('before').edit({time:1,value:.2}));
  const reopened = read('after');
  assert.equal(reopened.tracks.length,1);
  assert.equal(reopened.tracks[0].objectPermanentId,'after');
  files = patch(files,reopened.edit({time:2,value:.8}));
  assert.deepEqual(read('after').tracks[0].keyframes.map(k=>k.value.value),[.2,.8]);
});

test('one shared render call supports independent tracks in consecutive shots and removing just one',async()=>{
  const entry = 'index.mjs';
  let files = {[entry]:'function draw(local){return `<rect opacity="${local / 10}"/>`} export function frameSVG(sec){return "<svg>"+draw(sec)+"</svg>"}'};
  const shots = [{id:'first',start:0,end:4},{id:'second',start:4,end:8}];
  const render = async (source,t)=>(await import('data:text/javascript,'+encodeURIComponent(source))).frameSVG(t);
  async function inspect(index) {
    const shot = shots[index], time = shot.start+1;
    const snapshot = require('../runtime/poc/origin-tracer.cjs').instrumentSnapshotFiles(files,'data-trace');
    const svg = await render(snapshot.files[entry],time);
    const [origin,...callsiteIndices] = /<rect .*?data-trace="([\d:]+)"/.exec(svg)[1].split(':').map(Number);
    const session = {project:{entry,workspace:{files,revision:'c'}},originTable:snapshot.originTable,authorCues:shots};
    const node = {id:'slot',permanentId:shot.id,tag:'rect',runtime:true,origin:{index:origin,callsiteIndices,revision:'c'}};
    bindFrame(session,{revision:'c',nodes:[node],time,timeTarget:{kind:'cue'}});
    const context = {files,entry,frame:session.frame,acorn,postcss};
    const payload = command(session,'animation.editKeyframe',{layerId:node.id,permanentId:node.permanentId});
    const tracks = inspectAnimations(context).tracks;
    const edit = opts=>planEditAnimationKeyframe({...context,payload:{...payload,frame:session.frame,propertyKey:'opacity',time,...opts}});
    return {tracks,edit};
  }
  files = patch(files,(await inspect(0)).edit({value:.9}));
  assert.equal(await render(files[entry],2),'<svg><rect opacity="0.9"/></svg>');
  assert.equal(await render(files[entry],4),'<svg><rect opacity="0.4"/></svg>');
  assert.equal((await inspect(1)).tracks.length,0);
  files = patch(files,(await inspect(1)).edit({value:.2}));
  assert.equal(await render(files[entry],1),'<svg><rect opacity="0.9"/></svg>');
  assert.equal(await render(files[entry],4),'<svg><rect opacity="0.2"/></svg>');
  assert.equal(await render(files[entry],8),'<svg><rect opacity="0.8"/></svg>');
  const first = await inspect(0);
  assert.equal(first.tracks.length,1);
  assert.equal((await inspect(1)).tracks.length,1);
  files = patch(files,first.edit({action:'delete',keyframeId:first.tracks[0].keyframes[0].id}));
  assert.equal((await inspect(0)).tracks.length,0);
  assert.equal((await inspect(1)).tracks.length,1);
  assert.equal(await render(files[entry],1),'<svg><rect opacity="0.1"/></svg>');
  assert.equal(await render(files[entry],4),'<svg><rect opacity="0.2"/></svg>');
});

test('computed presentation values win over source attributes without introducing CSS matrix or path() syntax',()=>{
  const entry = 'art.svg';
  const files = {[entry]:'<svg xmlns="http://www.w3.org/2000/svg"><path id="a" style="fill:blue; opacity:.75" fill="red" opacity=".3" d="M1 1" transform="rotate(30)"/></svg>'};
  const svgAttrs = {fill:'red',opacity:'.3',d:'M1 1',transform:'rotate(30)'};
  const computedStyles = {fill:'rgb(0, 0, 255)',opacity:'0.75',d:'path("M 1 1")',transform:'matrix(0.866,0.5,-0.5,0.866,0,0)'};
  const inspection = inspectLayerProperties({files,entry,layerId:'a',svgAttrs,computedStyles,acorn,postcss});
  const get = key=>inspection.properties.find(p=>p.propertyKey===key);
  assert.equal(get('fill').currentValue,computedStyles.fill);
  assert.equal(get('fill').expressionText,'blue');
  assert.equal(get('opacity').currentValue,'0.75');
  assert.equal(get('d').currentValue,'M1 1');
  assert.equal(get('transform').currentValue,'rotate(30)');
});

for (const base of ['.65','${phase / 2}']) {
  test('JS inline opacity edits the winning declaration and restores '+base+' after deleting the last key',async()=>{
    const entry = 'index.mjs';
    const original = 'export function frameSVG(phase){return `<svg><circle opacity=".1" style="fill:red; opacity:'+base+'; stroke:blue"/></svg>`}';
    let files = {[entry]:original};
    const current = ()=>jsCurrent(files,'circle',0,'same','same');
    files = patch(files,current().edit({time:1,value:.4}));
    files = patch(files,current().edit({time:3,value:.8}));
    const {frameSVG} = await import('data:text/javascript,'+encodeURIComponent(files[entry]));
    // Use the JS result, preserving every significant digit of the
    // interpolation even when its shortest representation is longer.
    const midpoint=0.4+(0.8-0.4)*0.5;
    assert.equal(frameSVG(2),'<svg><circle opacity=".1" style="fill:red; opacity:'+midpoint+'; stroke:blue"/></svg>');
    const {tracks,edit} = current();
    files = patch(files,edit({action:'delete',keyframeIds:tracks[0].keyframes.map(k=>k.id)}));
    assert.equal(files[entry].trim(),original);
  });
}

test('GSAP literal evidence identifies a tween parameter without manufacturing a source keyframe',()=>{
  const entry='index.html';
  const source='<svg><circle id="a" opacity=".1"/></svg><script>gsap.to("#a",{opacity:0.8,duration:3})</script>';
  const start=source.indexOf('0.8');
  const model={properties:[{id:'fade',kind:'parameter',file:entry,start,end:start+3,name:'gsap.opacity',value:'0.8',objectId:'a'}]};
  const props=inspectLayerProperties({files:{[entry]:source},entry,model,layerId:'a',
    svgAttrs:{opacity:'.1'},computedStyles:{opacity:'0.4'},acorn,postcss});
  const opacity=props.properties.find(p=>p.propertyKey==='opacity');
  assert.equal(opacity.currentValue,'0.4');
  assert.equal(opacity.mechanism,'customFunction');
  assert.equal(opacity.animationMechanism,'procedural');
  assert.equal(opacity.confirmedParams[0].rawExpression,'0.8');
  assert.equal(opacity.sourceLocation.start,start);
  assert.equal(props.tracks.length,0);
});

test('SMIL evidence comes from real child elements, never named ancestors, script strings or implicit stops',()=>{
  const entry='index.html';
  const files = {[entry]:`<svg><g id="other"><circle r="2"><animate attributeName="opacity" begin="click" values=".1;.5" dur="2s"/></circle></g></svg>
     <script>const text='<circle id="fake"><animate attributeName="r" values="1;2" dur="5s"/></circle>';</script>`};
  const inspection=bound(files,entry,'circle');
  assert.equal(inspection.tracks.length,0);
  assert.equal(inspection.properties.find(p=>p.propertyKey==='opacity').animationMechanism,'svgSMIL');
});

test('shared caller inline styling composes a local opacity without replacing a sibling or unedited paint',async()=>{
  const entry='index.mjs';
  const files={[entry]:'function draw(){return `<circle style="opacity:.7; fill:red"/>`} export function frameSVG(sec){return "<svg>"+draw()+draw()+"</svg>"}'};
  const snapshot=require('../runtime/poc/origin-tracer.cjs').instrumentSnapshotFiles(files,'data-trace');
  const circles = snapshot.originTable.filter(o=>o.tag==='circle');
  const calls = snapshot.originTable.filter(o=>o.callee==='draw' && o.kind==='call');
  const session={project:{entry,workspace:{files,revision:1}},originTable:snapshot.originTable};
  const nodes=calls.map((call,i)=>({id:'c'+i,tag:'circle',runtime:true,svgAttrs:{style:'opacity:.7; fill:red'},
    origin:{index:circles[0].index,revision:1,callsiteIndices:[call.index]}}));
  bindFrame(session,{revision:1,nodes,time:1});
  const payload=command(session,'animation.editKeyframe',{layerId:'c1',propertyKey:'opacity',time:1,value:.2});
  const edited=patch(files,planEditAnimationKeyframe({entry,files,acorn,payload:{...payload,frame:session.frame}}));
  const {frameSVG}=await import('data:text/javascript,'+encodeURIComponent(edited[entry]));
  assert.equal(frameSVG(1),'<svg><circle style="opacity:.7; fill:red"/><circle style="opacity:0.2; fill:red"/></svg>');
});

test('native edits reject stale source locations, foreign key IDs and implicit endpoint clamping',()=>{
  const sample=bound(native,'index.html','path',0,[effect('Animation',null,4000,0,.8,.4)]);
  const target=sample.tracks.find(t=>t.mechanism==='waapi');
  const edit=options=>sample.edit({mechanism:'waapi',propertyKey:'opacity',value:.5,...options});
  assert.equal(edit({time:4.5}).ok,false);
  assert.equal(edit({action:'update',keyframeId:'other-layer-opacity-1'}).ok,false);
  assert.equal(edit({time:.5,sourceLocation:{...target.sourceLocation,start:0}}).ok,false);
});

test('WAAPI keeps both sides of an authored jump and targets the exact selected stop',()=>{
  const entry='index.html';
  const files={[entry]:native[entry].replace('{opacity:0.8},{opacity:0.4}',
    '{opacity:0.8},{opacity:0.6,offset:.5},{opacity:0.2,offset:.5},{opacity:0.4}')};
  const observed=effect('Animation',null,4000,0,.8,.6,.2,.4);
  observed.keyframes[1].computedOffset=observed.keyframes[2].computedOffset=.5;
  const current=bound(files,entry,'path',0,[observed]);
  const track=current.tracks.find(t=>t.mechanism==='waapi');
  assert.equal(track.keyframes.length,4);
  const update={action:'update',mechanism:'waapi',propertyKey:'opacity',value:.3};
  assert.equal(current.edit({...update,time:2}).ok,false);
  const changed=patch(files,current.edit({...update,keyframeIds:[track.keyframes[2].id]}));
  assert.equal(changed[entry],files[entry].replace('opacity:0.2,offset:.5','opacity:0.3,offset:.5'));
});

for (const count of [1,2]) test('a copied marker with '+count+' live nodes cannot authorize a local tag edit',()=>{
  const entry='index.html';
  const files={[entry]:'<svg xmlns="http://www.w3.org/2000/svg">'+
    '<rect x="2" opacity="1"><animate attributeName="fill" values="red;blue" dur="2s"/></rect>'+
    '<rect x="42" opacity="1"/></svg>'};
  const snapshot={files:{...files},originTable:[]};
  traceDocument(snapshot,entry,'data-source');
  const [copied,unique]=snapshot.originTable.filter(e=>e.tag==='rect');
  const session={project:{entry,workspace:{files,revision:1}},originTable:snapshot.originTable};
  function tile(id,entry) {
    return {id,tag:'rect',permanentId:'uid-'+id,runtime:true,svgAttrs:{opacity:'1'},
      origin:{revision:1,index:entry.index,reusedMarkup:entry===copied && count===1}};
  }
  const copies=Array.from({length:count},(_,n)=>tile('copy'+n,copied));
  bindFrame(session,{revision:1,nodes:[...copies,tile('tile',unique)],time:0.5});
  const context={files,entry,frame:session.frame,acorn,postcss};
  const animations=inspectAnimations(context);
  const planner=require('../operation-planner.cjs');
  for (const node of copies) {
    const payload=command(session,'animation.editKeyframe',{layerId:node.id,permanentId:node.permanentId});
    const properties=inspectLayerProperties({...context,...payload,animations,svgAttrs:node.svgAttrs}).properties;
    const {capabilities:caps}=properties.find(p=>p.propertyKey==='opacity');
    assert.ok(caps.runtime && caps.confirmShared && !caps.modify && !caps.persist && !caps.createTrack);
    assert.equal(planner.attributes(payload.evidence,{opacity:.4}).ok,false);
    const edit=(propertyKey,value)=>planEditAnimationKeyframe({...context,payload:{
      ...payload,frame:session.frame,propertyKey,time:.5,value,action:'upsert'}});
    assert.equal(edit('opacity',.4).ok,false);
    const owner=animations.tracks.find(t=>t.layerId===node.id && t.propertyKey==='fill');
    assert.ok(owner?.shared);
    assert.equal(edit('fill','#fff').needsScopeConfirmation,true);
  }
  const local=command(session,'property.set',{layerId:'tile'}).evidence;
  const result=patch(files,planner.attributes(local,{opacity:0.35}));
  assert.equal(result[entry],files[entry].replace('x="42" opacity="1"','x="42" opacity="0.35"'));
});

test('inserting another effect before two SMIL declarations keeps the existing source selections',()=>{
  const effect=v=>`<animate attributeName="opacity" dur="1s" values="0;${v}" repeatCount="indefinite"/>`;
  const read=values=>bound({'art.svg':'<svg><rect id="box">'+values.map(effect).join('')+'</rect></svg>'},
    'art.svg','rect').tracks;
  const one=read([.25]),two=read([.25,.75]),three=read([.5,.25,.75]);
  assert.equal(two[1].id,three[2].id);
  assert.equal(one[0].id,three[1].id);
  assert.equal(new Set(three.map(t=>t.id)).size,3);
});

test('source stops less than a microsecond apart remain distinct and a subframe move retains precision',()=>{
  const {editSequence}=require('../keyframe-sequence.cjs');
  const keys=[{id:'a',t:.5,v:0},{id:'b',t:.50000012,v:1}];
  const edited=editSequence(keys,{action:'move',keyframeId:'b',time:.50000034});
  assert.ok(edited.ok,edited.reason);
  assert.equal(edited.items[1].t,.50000034);
  const svg='<svg><rect id="box"><animate attributeName="opacity" values="0;0.5;1" keyTimes="0;0.50000012;1" dur="1s"/></rect></svg>';
  const [track]=bound({'art.svg':svg},'art.svg','rect').tracks;
  assert.equal(track.keyframes[1].time,Math.round(.50000012*254016000000));
});
