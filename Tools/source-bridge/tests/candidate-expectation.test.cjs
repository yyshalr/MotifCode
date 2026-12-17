'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
const {spawn}=require('node:child_process');
const readline=require('node:readline');
const {buildChecks}=require('../validation-plan.cjs');
function valueCheck(method,command,frame,result) {
  return buildChecks({method,command,frame,result}).checks[0];
}

const svg=content=>'<svg xmlns="http://www.w3.org/2000/svg">'+content+'</svg>';
async function project(t,source,entry='art.svg') {
  const tmp=fs.mkdtempSync(path.join(os.tmpdir(),'motif-candidate-'));
  const root=path.join(tmp,'project');
  fs.mkdirSync(root);
  fs.writeFileSync(path.join(root,entry),source);
  const child=spawn(process.execPath,[require.resolve('../bridge.cjs')],{stdio:['pipe','pipe','inherit']});
  const closed=new Promise(resolve=>child.once('close',resolve));
  const lines=readline.createInterface({input:child.stdout})[Symbol.asyncIterator]();
  t.after(async()=>{
    child.stdin.end();
    await closed;
    fs.rmSync(tmp,{recursive:true,force:true});
  });
  let id=0;
  async function send(method,params,expectedError) {
    child.stdin.write(JSON.stringify({id:++id,method,params})+'\n');
    const reply=JSON.parse((await lines.next()).value);
    assert.equal(reply.id,id);
    assert.equal(reply.error?.code,expectedError,reply.error?.message);
    return reply;
  }
  const call=async(method,params={})=>(await send(method,params)).result;
  async function propose(method,params,accept=false) {
    const {result,candidate}=await send(method,params);
    assert.ok(result.applied,result.reason);
    assert.ok(candidate);
    assert.deepEqual(await call('transaction.resolve',{token:candidate.token,accept}),{accepted:accept});
    return candidate;
  }
  async function bind(tag,time,...items) {
    const {revision,originTable}=await call('project.traceDraft');
    const origins=originTable.filter(x=>x.tag===tag);
    const nodes=items.map((fields,i)=>({tag,runtime:true,id:'runtime'+i,permanentId:'identity'+i,
      origin:{revision,index:origins[i].index},...fields}));
    assert.deepEqual(await call('project.bindFrame',{revision,time,nodes}),{instances:[]});
  }
  await call('project.open',{path:root,appData:path.join(tmp,'app-data'),entry,validateEdits:true});
  return {tmp,root,send,call,bind,propose};
}

test('bound commands carry expected paint, opacity, geometry and path conversion for an anonymous node',async t=>{
  const {bind,propose,call}=await project(t,svg('<g><rect width="10" height="5"/></g>'));
  const target={time:2.5,tag:'rect',elementPath:[0,0]};
  await bind('rect',2.5,{elementPath:[0,0]});
  const layerId='runtime0',objectId=layerId;
  const property=await propose('property.set',{layerId,key:'width',value:'15',
    evidence:{node:{domId:'untrusted'}},elementPath:[12]});
  assert.deepEqual(property.validation.checks[0],{...target,values:{width:'15'}});
  const paint=await propose('vector.setAppearance',{objectId,
    appearance:{fill:'#336699',strokeWidth:2,strokeLineCap:'round',strokeOpacity:0.8}});
  assert.deepEqual(paint.validation.checks[0],{...target,values:{fill:'#336699','stroke-width':'2',
    'stroke-linecap':'round','stroke-opacity':'0.8'}});
  const composite=await propose('layer.compositing',{layerId,opacity:0.54,blendMode:'multiply'});
  assert.deepEqual(composite.validation.checks[0],{...target,values:{opacity:'0.54','mix-blend-mode':'multiply'}});
  const pathD='M0 0L6 0L6 2Z';
  const converted=await propose('vector.replacePath',{objectId,pathD,convertToPath:true});
  assert.deepEqual(converted.validation.checks[0],{...target,tag:'path',values:{d:pathD}});
  assert.equal((await call('project.diff')).dirty,false);
});

test('duplicate runtime IDs require a path and synthetic layer IDs are never DOM selectors',async t=>{
  const source=svg('<path d="M1 2"/><path d="M3 4"/>')+
    '<script>for(const path of document.querySelectorAll("path")) path.id="dup";</script>';
  const {bind,propose}=await project(t,source,'index.html');
  const params={objectId:'runtime1',pathD:'M2 3L4 5',convertToPath:false};
  await bind('path',1,{domId:'dup',elementPath:[0]},{domId:'dup',elementPath:[1]});
  assert.deepEqual((await propose('vector.replacePath',params)).validation.checks[0],
    {tag:'path',time:1,elementPath:[1],values:{d:params.pathD}});
  await bind('path',1,{},{});
  assert.equal((await propose('vector.replacePath',params)).validation.checks[0],undefined);
});

test('world-space verification uses the bound parent and world matrices, including a rotated, scaled parent',async t=>{
  const source=svg('<g transform="matrix(0 2 -2 0 10 20)"><rect id="actual" transform="translate(1 5)"/></g>');
  const {bind,propose}=await project(t,source);
  const target={elementPath:[0,0],id:'actual',tag:'rect',time:1};
  const worldMatrix=[0,2,-2,0,0,22];
  await bind('rect',1,{domId:'actual',elementPath:[0,0],svgParentMatrix:[0,2,-2,0,10,20],svgWorldMatrix:worldMatrix});
  const transform=delta=>propose('edit.transform',{objectId:'runtime0',delta,worldMatrix,parentWorldMatrix:[1,0,0,1,0,0]});
  assert.deepEqual((await transform({dx:4,dy:6})).validation.checks[0],{...target,worldMatrix:[0,2,-2,0,4,28]});
  assert.deepEqual((await transform({dRotDeg:90,pivot:{x:0,y:0}})).validation.checks[0],
    {...target,worldMatrix:[-2,0,0,-2,-22,0]});
});

test('only an observed, replacing key at the current playhead has a value expectation',async t=>{
  const {bind,propose,call}=await project(t,svg('<rect width="10" height="5"/>'));
  const target={tag:'rect',elementPath:[0],time:2.5};
  await bind('rect',2.5,{elementPath:[0]});
  const key={layerId:'runtime0',propertyKey:'opacity',action:'upsert',time:2.5,value:'0.54'};
  assert.equal((await propose('animation.editKeyframe',{...key,time:3})).validation.checks[0],undefined);
  assert.equal((await propose('animation.editKeyframe',{...key,propertyKey:'transform',value:'translate(5 0)'})).validation.checks[0],undefined);
  assert.deepEqual((await propose('animation.editKeyframe',key,true)).validation.checks[0],{...target,values:{opacity:'0.54'}});
  await bind('rect',2.5,{elementPath:[0]});
  const track=(await call('animation.inspect')).tracks[0];
  const update={layerId:'runtime0',action:'update',mechanism:track.mechanism,propertyKey:'opacity',
    keyframeId:track.keyframes[0].id,value:'0.67'};
  assert.deepEqual((await propose('animation.editKeyframe',update)).validation.checks[0],{...target,values:{opacity:'0.67'}});
});

test('a dynamic JS overlay checks the current opacity without replacing the authored transform',async t=>{
  const source='export function frameSVG(clock){return `<svg><rect opacity="${clock/10}" transform="translate(${clock} 0)"/></svg>`}';
  const {bind,propose}=await project(t,source,'index.mjs');
  await bind('rect',2.5,{elementPath:[0]});
  const candidate=await propose('animation.editKeyframe',
    {layerId:'runtime0',propertyKey:'opacity',action:'upsert',time:2.5,value:'0.54'});
  assert.deepEqual(candidate.validation.checks[0],{tag:'rect',time:2.5,elementPath:[0],values:{opacity:'0.54'}});
  const {frameSVG}=await import('data:text/javascript,'+encodeURIComponent(candidate.files['index.mjs']));
  assert.match(frameSVG(2.5),/opacity="0.54"/);
  assert.match(frameSVG(3),/transform="translate\(3 0\)"/);
});

test('CSS and WAAPI key edits use the measured animation progress with the correct delay',async t=>{
  const source='<style>.pulse{animation:fade 2s linear 0.5s both}@keyframes fade{from{opacity:0.2}to{opacity:0.8}}</style>'+
    svg('<circle class="pulse" r="2"/><rect class="box" width="5" height="7"/>')+
    '<script>document.querySelector(".box").animate([{opacity:0.2},{opacity:0.8}],{duration:3000,fill:"both"});</script>';
  const {bind,call,propose}=await project(t,source,'index.html');
  const cases=[
    ['circle',0,'cssKeyframes','CSSAnimation','fade',2000,500],
    ['rect',1,'waapi','Animation',null,3000,0]
  ];
  for (const [tag,index,mechanism,kind,name,duration,delay] of cases) {
    const effect={kind,name,computedTiming:{duration,delay,progress:0.5},
      keyframes:['0.2','0.8'].map((opacity,i)=>({computedOffset:i,properties:{opacity}}))};
    await bind(tag,1.5,{elementPath:[index],runtimeAnimations:[effect]});
    const track=(await call('animation.inspect')).tracks.find(t=>t.mechanism===mechanism);
    assert.ok(track?.editable);
    const candidate=await propose('animation.editKeyframe',{layerId:'runtime0',action:'upsert',propertyKey:'opacity',
      mechanism,sourceLocation:track.sourceLocation,time:1.5,value:'0.6'});
    assert.deepEqual(candidate.validation.checks[0],{tag,time:1.5,elementPath:[index],values:{opacity:'0.6'}});
  }
});

test('native timing, conflicting effects and expressions cannot imply a rendered value',()=>{
  const effect={computedTiming:{duration:2000,delay:500,progress:0.5},keyframes:[{properties:{opacity:'0'}}]};
  const node={id:'A',tag:'g',runtime:true,domId:'group',runtimeAnimations:[effect]};
  const track={layerId:'A',propertyKey:'opacity',mechanism:'cssKeyframes'};
  const frame={time:1.5,byId:new Map([['A',node]]),animations:{rawTracks:[track],smilEffects:[]}};
  const command={time:1.5,value:'0.4',propertyKey:'opacity',evidence:{node,layerId:'A'}};
  const read=()=>valueCheck('animation.editKeyframe',command,frame,{});
  assert.deepEqual(read(),{time:1.5,id:'group',tag:'g',values:{opacity:'0.4'}});
  effect.computedTiming.progress=0.7;
  assert.equal(read(),undefined);
  effect.computedTiming.progress=0.5;
  frame.animations.rawTracks.push({...track,mechanism:'waapi'});
  assert.equal(read(),undefined);
  assert.equal(valueCheck('property.editExpression',command,frame,{}),undefined);
  assert.equal(valueCheck('property.set',{...command,key:'fill',value:'var(--accent)'},frame,{}),undefined);
});

test('audio history retains the active asset reference even when save has already materialized its bytes',async t=>{
  const {tmp,root,call,propose,send}=await project(t,svg('<rect/>'));
  const sourcePath=path.join(tmp,'tone.wav');
  const bytes=Buffer.from('524946462600000057415645666d74201000000001000100401f0000803e00000200100064617461020000000000','hex');
  fs.writeFileSync(sourcePath,bytes);
  const imported=await propose('asset.importAudio',{sourcePath},true);
  const [audio]=Object.keys(imported.pendingAssets);
  const undo=await send('history.undo',{});
  assert.equal(undo.result.audioAssetPath,audio);
  assert.deepEqual(undo.candidate.pendingAssets,{});
  await call('transaction.resolve',{token:undo.candidate.token,accept:true});
  const {result:staged,candidate:redo}=await send('history.redo',{});
  assert.equal(redo.pendingAssets[audio],bytes.toString('base64'));
  await call('transaction.resolve',{token:redo.token,accept:true});
  assert.equal(staged.audioAssetPath,audio);
  assert.equal(staged.restoredAssets[audio],bytes.toString('base64'));
  const pending=await call('project.prepareSave');
  assert.ok((await call('project.save',{validationToken:pending.token})).saved);
  for (const method of ['history.undo','history.redo']) {
    const {result:history,candidate}=await send(method,{});
    assert.deepEqual(candidate.pendingAssets,{});
    await call('transaction.resolve',{token:candidate.token,accept:true});
    assert.equal(history.audioAssetPath,audio);
    assert.deepEqual(history.pendingAssetPaths,[]);
    assert.deepEqual(fs.readFileSync(path.join(root,audio)),bytes);
  }
  const {revision}=await call('project.traceDraft');
  await propose('source.setFile',{file:'art.svg',text:svg('<rect x="1"/>'),
    expectedText:svg('<rect/>'),expectedRevision:revision},true);
  const {result,candidate}=await send('history.undo',{});
  assert.ok(result.applied);
  assert.equal(result.audioAssetPath,undefined);
  await call('transaction.resolve',{token:candidate.token,accept:true});
});

test('blend mode inspection, property and compositing commands use the same local CSS plan',async t=>{
  const key='mix-blend-mode', layerId='runtime0', value='color-dodge';
  for (const [entry,source,tag,fields] of [
    ['art.svg',svg('<rect width="16" height="9"/>'),'rect',{}],
    ['art.svg',svg('<style>g{mix-blend-mode:multiply !important}</style><g style="fill:red;mix-blend-mode:screen !important"><rect/></g>'),'g',
      {matchedStyles:{[key]:'important'},svgAttrs:{style:'fill:red;mix-blend-mode:screen !important'}}],
    ['index.html','<body><div>Box</div></body>','div',{namespaceURI:'http://www.w3.org/1999/xhtml'}]
  ]) {
    const {bind,call,propose}=await project(t,source,entry);
    await bind(tag,0,{elementPath:[tag==='g'?1:0],computedStyles:{[key]:tag==='g'?'screen':'normal'},...fields});
    const {properties}=await call('property.inspect',{layerId});
    const cap=properties.find(p=>p.propertyKey===key).capabilities;
    assert.ok(cap.runtime && cap.modify && cap.persist && !cap.confirmShared,tag);
    const single=await propose('property.set',{layerId,key,value});
    const composite=await propose('layer.compositing',{layerId,blendMode:value});
    assert.deepEqual(single.files,composite.files);
    assert.deepEqual(single.validation.checks[0],composite.validation.checks[0]);
    assert.deepEqual(single.validation.checks[0].values,tag==='g'?{[key]:value,isolation:'isolate'}:{[key]:value});
    assert.match(single.files[entry],/mix-blend-mode:\s*color-dodge/);
    if (tag==='g') {
      assert.match(single.files[entry],/fill:red/);
      assert.match(single.files[entry],/isolation:\s*isolate/);
      assert.equal(single.files[entry].match(/!important/g).length,2);
      for (const [mode,isolation] of [['normal','isolate'],['passThrough','auto']]) {
        const reset=await propose('layer.compositing',{layerId,blendMode:mode});
        assert.match(reset.files[entry],/mix-blend-mode:\s*normal\s*!important/);
        assert.match(reset.files[entry],new RegExp('isolation:\\s*'+isolation));
        assert.deepEqual(reset.validation.checks[0].values,{[key]:'normal',isolation});
      }
    } else assert.doesNotMatch(single.files[entry],/isolation/);
  }
});

test('blend mode edits respect animation drivers, CSS variables and single-value boundaries',async t=>{
  const key='mix-blend-mode', layerId='runtime0';
  for (const [style,fields,value] of [
    ['mix-blend-mode:var(--mode)',{},'screen'],
    ['',{runtimeAnimations:[{kind:'Animation',keyframes:[{properties:{mixBlendMode:'multiply'}}]}]},'screen'],
    ['',{},'multiply;fill:red']
  ]) {
    const {bind,call}=await project(t,svg('<rect style="'+style+'"/>'));
    await bind('rect',0,{elementPath:[0],computedStyles:{[key]:'multiply'},svgAttrs:{style},...fields});
    if (value==='screen') {
      const {properties}=await call('property.inspect',{layerId});
      const cap=properties.find(p=>p.propertyKey===key).capabilities;
      assert.ok(cap.runtime && !cap.modify);
    }
    const single=await call('property.set',{layerId,key,value});
    const composite=await call('layer.compositing',{layerId,blendMode:value});
    assert.ok(!single.applied && single.previewOnly);
    // Different requests cannot reuse a confirmation, even when their
    // computed capabilities and refusal are identical.
    assert.notEqual(single.decision.digest,composite.decision.digest);
    assert.equal(single.decision.operation,'property.set');
    assert.equal(composite.decision.operation,'layer.compositing');
    assert.deepEqual(single,{...composite,decision:{...composite.decision,operation:'property.set',digest:single.decision.digest}});
    assert.equal((await call('project.diff')).dirty,false);
  }
});

test('P0-04 shared SVG owners require the same choice for each production command',async t=>{
  const source=svg('<circle id="dot" fill="red" r="2"/><use id="a" href="#dot"/><use id="b" href="#a"/>');
  const {bind,call,send}=await project(t,source);
  await bind('circle',0,{elementPath:[0],domId:'dot',svgAttrs:{id:'dot',r:'2',fill:'red'}});
  const target='runtime0';
  const scope=await call('edit.scope',{objectId:target});
  assert.deepEqual(scope.affectedObjects.sort(),['a','b',target]);
  const descriptor=(await call('property.inspect',{layerId:target})).properties.find(p=>p.propertyKey==='fill');
  assert.equal(descriptor.capabilities.confirmShared,true);
  assert.deepEqual(descriptor.affectedInstances.sort(),['a','b',target]);
  for (const [method,input] of [
    ['property.set',{layerId:target,key:'fill',value:'blue'}],
    ['vector.setAppearance',{objectId:target,appearance:{fill:'blue'}}],
    ['layer.compositing',{layerId:target,opacity:.5}],
    ['edit.transform',{objectId:target,delta:{dx:5}}]
  ]) {
    const rejected=await send(method,input);
    assert.equal(rejected.result.needsScopeConfirmation,true,method);
    assert.equal(rejected.candidate,undefined);
    const params={...input,scope:'global'};
    const decision=await call('operation.inspect',{method,params});
    assert.equal(decision.ok,true);
    const direct=await send(method,params,'SHARED_SCOPE_REQUIRED');
    assert.equal(direct.error?.code,'SHARED_SCOPE_REQUIRED');
    const stale=await send(method,{...params,scope:'local',planDigest:decision.digest},'STALE_MAPPING');
    assert.equal(stale.error?.code,'STALE_MAPPING');
    const staged=await send(method,{...params,planDigest:decision.digest});
    assert.ok(staged.result.applied,staged.result.reason);
    assert.deepEqual(staged.result.scopeInfo.affectedObjects.sort(),['a','b',target]);
    assert.ok(staged.candidate.files['art.svg'].includes('<use id="a" href="#dot"/><use id="b" href="#a"/>'));
    await call('transaction.resolve',{token:staged.candidate.token,accept:false});
  }
  assert.equal((await call('project.diff')).dirty,false);
});

test('new dangling resource references never stage a candidate',async t=>{
  const {bind,send,call}=await project(t,svg('<path id="icon" d="M1 3"/>'));
  await bind('path',0,{elementPath:[0],domId:'icon'});
  const reply=await send('layer.compositing',{layerId:'runtime0',maskRef:'#absent'});
  assert.equal(reply.result.applied,false);
  assert.equal(reply.candidate,undefined);
  assert.match(reply.result.reason,/引用/);
  assert.equal((await call('project.diff')).dirty,false);
});

test('reordering compares each new shot against its original local time',()=>{
  const a={id:'a',start:0,end:1}, b={id:'b',start:1,end:3};
  const plan=buildChecks({method:'timeline.reorderShots',command:{shotIds:['b','a']},frame:{time:.5,shot:a},
    authorCues:[a,b],base:{files:{}},result:{shots:[{...b,start:0,end:2},{...a,start:2,end:3}]}});
  for (const [time,base] of [[0,1],[1,2],[2,0],[2.5,.5]]) {
    assert.ok(plan.compareAt.includes(time));
    assert.equal(plan.clockPairs.find(pair=>pair.time===time)?.base,base);
  }
});

test('validation observes comparison boundaries in author seconds, with shadowing and shifted local time',async t=>{
  const script=`<script>const start=11.5; window.__seek=seconds=>{
    const t=seconds-start;
    if (0 < t && t < .05) document.getElementById('peer').setAttribute('fill','lime');
    const unrelated=seconds=>seconds>966;
  }</script>`;
  const {bind,propose}=await project(t,svg('<rect id="tile" width="10" height="5"/><circle id="peer"/>')+script,'index.html');
  await bind('rect',1,{elementPath:[0],domId:'tile'});
  const {validation}=await propose('property.set',{layerId:'runtime0',key:'width',value:'15'});
  assert.ok(validation.compareAt.includes(11.5));
  assert.ok(validation.compareAt.some(t=>t>11.5 && t<11.55));
  assert.ok(!validation.compareAt.some(t=>t>12));
});
