'use strict';
const {command}=require('../operation-planner.cjs');
const {inspectLayerProperties}=require('../operation-planner.cjs');

const {test}=require('node:test');
const assert=require('node:assert/strict');
const vm=require('node:vm');
const acorn=require('../runtime/node_modules/acorn');
const postcss=require('../runtime/node_modules/postcss');
const {applyRanges}=require('../source-translator.cjs');
const {traceDocument,bindFrame}=require('../frame-evidence.cjs');
const {parseMarkup,validateSource}=require('../runtime/engine/source-syntax.cjs');
const {htmlElements,htmlNS}=require('../html-ops.cjs');
const {inspectAnimations}=require('../frame-evidence.cjs');
const {planEditAnimationKeyframe}=require('../operation-planner.cjs');
require('../layer-ops.cjs').setTemplateParser(acorn);

const entry='index.html';
const styles={position:'absolute',display:'block',opacity:'0.7',transform:'matrix(1, 0, 0, 1, 10, 12)',
  color:'rgb(0, 0, 0)','background-color':'rgb(255, 255, 255)','border-radius':'5px',
  left:'15px',top:'4px',width:'40px',height:'22px'};
const effect=(kind,name,duration,key,values)=>({kind,name,computedTiming:{duration,delay:0},
  keyframes:values.map((value,i)=>({computedOffset:i/(values.length-1),properties:{[key]:value}}))});
const times=track=>track.keyframes.map(k=>k.time/254016000000);

// Observe the literal fixture scripts on their selected fixture element.
// The inspector gets no WAAPI track from a declaration that never ran.
function observeScripts(source,nodes) {
  const document={querySelector(selector) {
    const node=nodes.find(n=>selector.startsWith('.') ? n.svgAttrs.class?.split(/\s+/).includes(selector.slice(1)) :
      selector==='#'+n.svgAttrs.id);
    if (!node) return null;
    return {animate(frames,options) {
      const list=frames.map(({offset,easing,composite,...properties},index)=>({
        computedOffset:offset??index/(frames.length-1),easing,composite,properties
      }));
      (node.runtimeAnimations??=[]).push({kind:'Animation',playState:'paused',computedTiming:{delay:0,...options},keyframes:list});
    }};
  }};
  for (const script of source.matchAll(/<script>([\s\S]*?)<\/script>/g)) vm.runInNewContext(script[1],{document},{timeout:200});
}

function inspect(source,options={}) {
  const files={[entry]:source};
  const snapshot={files:{...files},originTable:[]};
  traceDocument(snapshot,entry,'data-trace');
  const session={project:{entry,workspace:{files,revision:'a'}},originTable:snapshot.originTable};
  const elements=htmlElements(parseMarkup(entry,source,()=>{}));
  const nodes=snapshot.originTable.filter(o=>o.html && o.tag==='div').map((o,i)=>({
    id:'div'+i,permanentId:'identity'+i,tag:o.tag,namespaceURI:htmlNS,runtime:true,
    origin:{index:o.index,revision:'a'},elementPath:o.elementPath,svgAttrs:elements.get(o.start).attrs,
    computedStyles:styles,svgParentMatrix:[1,0,0,1,0,0],...(i===0?options:{})
  }));
  if (source.includes('.animate(')) {
    for (const n of nodes) n.runtimeAnimations=(n.runtimeAnimations??[]).filter(a=>a.kind!=='Animation');
    observeScripts(source,nodes);
  }
  bindFrame(session,{revision:'a',nodes,time:.5});
  const context={files,entry,frame:session.frame,acorn,postcss};
  const payload=command(session,'animation.editKeyframe',{layerId:'div0'});
  const animations=inspectAnimations(context);
  const props=inspectLayerProperties({...context,...payload,animations});
  const plan=params=>planEditAnimationKeyframe({...context,payload:{...payload,frame:session.frame,...params}});
  return {tracks:animations.tracks,property:key=>props.properties.find(p=>p.propertyKey===key),plan,
    edit(params) {
      const result=plan(params);
      assert.equal(result.ok,true,result.reason);
      const next=applyRanges(source,result.edits,entry);
      validateSource(entry,next);
      return next;
    }};
}

test('an anonymous HTML box accepts native CSS units and no SVG geometry or SMIL',()=>{
  const source='<div width="100"></div><div></div>';
  const sample=inspect(source);
  for (const key of ['opacity','transform','color','background-color','border-radius','left','top','width','height']) {
    const descriptor=sample.property(key);
    assert.equal(descriptor.currentValue,styles[key]);
    assert.equal(descriptor.capabilities.createTrack,true,key);
    assert.equal(descriptor.capabilities.firstValue,styles[key]);
    const updated=sample.edit({propertyKey:key,time:.5,value:styles[key]});
    const [track]=inspect(updated).tracks;
    assert.equal(track.layerId,'div0');
    assert.equal(track.propertyKey,key);
    assert.equal(track.mechanism,'waapi');
    assert.deepEqual(times(track),[.5]);
    assert.doesNotMatch(updated,/<animate|data-trace| id=|\.motif/);
  }
  assert.equal(sample.property('transform').capabilities.additiveTransform,false);
  assert.equal(sample.property('width').canExpressionWrite,false);
  assert.equal(sample.property('fill'),undefined);
  assert.equal(sample.plan({mechanism:'svgSMIL',propertyKey:'opacity',time:.5,value:.8}).ok,false);
  assert.equal(sample.plan({propertyKey:'transform',time:.5,value:'translate(1 2)'}).ok,false);
});

test('a new standalone WAAPI effect keeps existing CSS, one real first stop and a movable interval',()=>{
  const css='<style>.box{animation:fade 3s linear both}@keyframes fade{from{opacity:.3}to{opacity:.9}}</style>';
  let source='<!doctype html><html><head>'+css+'</head><body><div class="box"></div><div></div></body></html>';
  const fade=effect('CSSAnimation','fade',3000,'opacity',['.3','.9']);
  const read=()=>inspect(source,{runtimeAnimations:[fade]});
  const track=()=>read().tracks.find(t=>t.propertyKey==='transform');
  const edit=params=>{source=read().edit({propertyKey:'transform',...params});};
  assert.equal(read().property('opacity').capabilities.editTrack,true);
  assert.equal(read().property('transform').capabilities.createTrack,true);
  edit({time:1,value:'translateX(10px)'});
  assert.equal(source.includes(css),true);
  assert.deepEqual(times(track()),[1]);
  assert.equal(read().property('transform').capabilities.editTrack,true);
  assert.equal(read().property('transform').capabilities.createTrack,false);
  function play() {
    let result;
    vm.runInNewContext(source.match(/<script>([\s\S]*?)<\/script>/)[1],{document:{querySelector(selector) {
      assert.equal(selector,'.box');
      return {animate:(frames,timing)=>{result=JSON.parse(JSON.stringify([frames,timing]));}};
    }}});
    return result;
  }
  assert.deepEqual(play(),[[{offset:1,transform:'translateX(10px)'}],{duration:0,delay:1000,fill:'forwards'}]);
  edit({mechanism:'waapi',time:2,value:'translateX(60px)'});
  edit({time:.5,value:'translateX(0px)'});
  assert.deepEqual(times(track()),[.5,1,2]);
  assert.deepEqual(play()[1],{duration:1500,delay:500,fill:'forwards'});
  edit({action:'move',time:2.5,keyframeId:track().keyframes[2].id});
  assert.deepEqual(times(track()),[.5,1,2.5]);
  edit({action:'delete',keyframeIds:track().keyframes.slice(1).map(k=>k.id)});
  assert.deepEqual(times(track()),[.5]);
  assert.deepEqual(play()[1],{duration:0,delay:500,fill:'forwards'});
  edit({action:'delete',keyframeId:track().keyframes[0].id});
  assert.equal(track(),undefined);
  assert.equal(read().tracks.length,1);
  assert.ok(source.includes(css));
});

test('native WAAPI JS names map to one CSS descriptor while edits preserve other properties and units',()=>{
  let source='<div class="tile"></div><script>document.querySelector(".tile").animate('+
    '[{backgroundColor:"#123",left:"0px"},{backgroundColor:"#abc",left:"40px"}],{duration:2000,fill:"both"});</script>';
  const observed=effect('Animation','',2000,'backgroundColor',['#123','#abc']);
  observed.keyframes.forEach((k,i)=>{k.properties.left=(i*40)+'px';});
  const read=()=>inspect(source,{runtimeAnimations:[observed]});
  assert.equal(read().property('backgroundColor'),undefined);
  assert.equal(read().property('background-color').capabilities.editTrack,true);
  source=read().edit({mechanism:'waapi',propertyKey:'background-color',time:1,value:'#fff'});
  assert.match(source,/['"]backgroundColor['"]:\s*'#fff'/);
  assert.deepEqual(times(read().tracks.find(t=>t.propertyKey==='background-color')),[0,1,2]);
  assert.deepEqual(times(read().tracks.find(t=>t.propertyKey==='left')),[0,2]);
  source=read().edit({propertyKey:'left',time:1,value:20});
  assert.match(source,/['"]left['"]:\s*'20px'/);
  assert.doesNotMatch(source,/background-color/);
});

test('ambiguous, superseded, layout-inert or unbound effects cannot create a false HTML key',()=>{
  const props={propertyKey:'opacity',time:.5,value:.8};
  for (const [source,options,key] of [
    ['<div style="opacity:0.5 !important"></div>',{},'opacity'],
    ['<div></div>',{matchedStyles:{opacity:'important'}},'opacity'],
    ['<div></div>',{computedStyles:{...styles,position:'static'}},'left'],
    ['<div></div>',{runtimeAnimations:[effect('Animation','',1000,'opacity',['0','1'])]},'opacity'],
    ['<div></div>',{elementPath:[5]},'opacity'],
    ['<meta http-equiv="Content-Security-Policy" content="script-src none"><div></div>',{},'opacity']
  ]) {
    const sample=inspect(source,options);
    assert.equal(sample.property(key).capabilities.createTrack,false);
    assert.equal(sample.plan({...props,propertyKey:key}).ok,false);
  }
});

test('repeated author classes do not leak a new native effect to siblings',()=>{
  const initial='<div class="box"></div><div class="box"></div>';
  const first=inspect(initial).edit({propertyKey:'opacity',value:.25,time:0});
  const selector=first.match(/querySelector\("\.([\w-]+)"\)/)[1];
  assert.ok(first.startsWith('<div class="box '+selector+'"></div><div class="box"></div>'));
  vm.runInNewContext(first.match(/<script>([\s\S]*?)<\/script>/)[1],{document:{querySelector:()=>null}});
  const second=inspect(first).edit({propertyKey:'background-color',value:'#abc',time:2});
  assert.equal(second.split('querySelector(".'+selector+'")').length,3);
  assert.deepEqual(inspect(second).tracks.map(t=>[t.layerId,t.propertyKey,times(t)]),
    [['div0','opacity',[0]],['div0','background-color',[2]]]);
});

test('script-driven inline transform blocks replacement without blocking opacity',()=>{
  const source='<div style="opacity: 0.7"></div>';
  const sample=inspect(source,{svgAttrs:{style:'opacity: 0.7; transform: translateX(12px)'}});
  assert.equal(sample.property('transform').capabilities.createTrack,false);
  assert.equal(sample.property('opacity').capabilities.createTrack,true);
  const updated=sample.edit({propertyKey:'opacity',time:1,value:0.2});
  assert.doesNotMatch(updated,/translateX/);
});

test('source-only requests do not treat HTML or an inactive JS branch as SVG animations',()=>{
  const source='<div id="item"><animate attributeName="opacity" dur="2s" values="0;1"></animate></div>'+
    '<script>if(false) document.querySelector("#item").animate([{opacity:0},{opacity:1}],1000);</script>';
  assert.deepEqual(inspect(source).tracks,[]);
  const plan=planEditAnimationKeyframe({files:{[entry]:source},entry,acorn,postcss,
    payload:{layerId:'item',propertyKey:'opacity',time:1,value:.25,mechanism:'svgSMIL'}});
  assert.equal(plan.ok,false);
});
