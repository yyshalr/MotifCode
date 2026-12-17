'use strict';
const {command}=require('../operation-planner.cjs');
const {inspectLayerProperties}=require('../operation-planner.cjs');

const {test}=require('node:test');
const assert=require('node:assert/strict');
const acorn=require('../runtime/node_modules/acorn');
const {instrumentSnapshotFiles}=require('../runtime/poc/origin-tracer.cjs');
const {traceDocument,bindFrame}=require('../frame-evidence.cjs');
const {applyRanges,traceConversions}=require('../source-translator.cjs');
const {inspectAnimations}=require('../frame-evidence.cjs');
const {planEditAnimationKeyframe}=require('../operation-planner.cjs');
const planner=require('../operation-planner.cjs');
require('../layer-ops.cjs').setTemplateParser(acorn);

const render=async(src,time)=>(await import('data:text/javascript,'+encodeURIComponent(src))).frameSVG(time);

function bind(src,entry,draft,nodes,time,shots=[]) {
  const files={[entry]:src};
  const session={project:{entry,workspace:{revision:1,files}},originTable:draft.originTable,authorCues:shots};
  bindFrame(session,{revision:1,nodes,time,timeTarget:shots.length?{kind:'cue'}:{kind:'instance'}});
  const args={entry,files,acorn,frame:session.frame};
  const tracks=inspectAnimations(args).rawTracks;
  const select=i=>command(session,'animation.editKeyframe',{layerId:nodes[i].id,propertyKey:'opacity'}).evidence;
  const apply=plan=>{
    assert.ok(plan.ok,plan.reason);
    return applyRanges(src,plan.edits,entry);
  };
  const plan=(i,params)=>planEditAnimationKeyframe({...args,payload:{
    evidence:select(i),layerId:nodes[i].id,frame:session.frame,propertyKey:'opacity',...params
  }});
  return {
    apply,plan,tracks,select,
    key:(i,value)=>apply(plan(i,{time,value})),
    caps:i=>inspectLayerProperties({...args,layerId:nodes[i].id,evidence:select(i),computedStyles:{opacity:'1'}})
      .properties.find(p=>p.propertyKey==='opacity').capabilities
  };
}

async function scene(src,time=0,shots) {
  const entry='art.mjs';
  const draft=instrumentSnapshotFiles({[entry]:src},'data-trace');
  traceConversions(draft,'data-trace');
  const output=await render(draft.files[entry],time);
  const nodes=[...output.matchAll(/<(circle|path)\b([^<>]*)/g)].map(([,tag,attrs],i)=>{
    const [index,...callsiteIndices]=attrs.match(/ data-trace=["']([\d:]+)["']/)[1].split(':').map(Number);
    const peer=attrs.match(/ data-trace-peer=["'](\d+)["']/);
    const origin={revision:1,index,callsiteIndices,iterationIndex:peer?Number(peer[1]):undefined};
    return {tag,id:'node'+i,runtime:true,origin};
  });
  return bind(src,entry,draft,nodes,time,shots);
}

for (const indexed of [true,false]) {
  test('converted and native path branches keep separate animation owners '+(indexed?'in a loop':'in a helper'),async()=>{
    let src=indexed
      ? 'function dot(i){return `<circle r="${i+1}"/>`} function line(i){return `<path d="M0 ${i}"/>`} '+
        'export function frameSVG(sec){return `<svg>${Array.from({length:2},(_,i)=>sec<1?dot(i):line(i)).join("")}</svg>`}'
      : 'function draw(sec){return sec<1?`<circle r="1"/>`:`<path d="M0 0"/>`} '+
        'export function frameSVG(sec){return `<svg>${draw(sec)}</svg>`}';
    const original=await render(src,1);
    const first=await scene(src);
    src=first.apply(planner.attributes(first.select(0),{d:'M4 7'},{convertToPath:true}));
    src=(await scene(src)).key(0,0.2);
    src=(await scene(src,0.5)).key(0,0.8);
    assert.equal(await render(src,1),original);
    const other=await scene(src,1);
    assert.equal(other.tracks.length,0);
    assert.equal(other.caps(0).createTrack,true);
    src=other.key(0,0.3);
    if (indexed) src=(await scene(src,1)).key(1,0.9);
    const converted=await scene(src,0.25);
    assert.equal(converted.tracks.length,1);
    assert.equal(converted.caps(0).editTrack,true);
    assert.equal(await render(src,0.25),'<svg><path d="M4 7" opacity="0.5"/>'+(indexed?'<circle r="2"/>':'')+'</svg>');
    const second='<svg><path d="M0 0" opacity="0.3"/>'+(indexed?'<path d="M0 1" opacity="0.9"/>':'')+'</svg>';
    assert.equal(await render(src,1),second);
    src=converted.apply(converted.plan(0,{action:'delete',keyframeIds:converted.tracks[0].keyframes.map(k=>k.id)}));
    assert.doesNotMatch(await render(src,0),/opacity=/);
    assert.equal(await render(src,2),second);
  });
}

const shots=[{id:'a',start:0,end:1},{id:'b',start:1,end:3}];
test('a cached drawing is sampled at one render use, once per frame and only in its own shot',async()=>{
  const producer='let calls=0; function draw(){calls++;return `<circle r="2"/>`} const mark=draw(); ';
  let src=producer+'export function frameSVG(phase){return `<svg>${mark}${mark}${calls}</svg>`}';
  const first=await scene(src,0,shots);
  assert.equal(first.caps(0).createTrack,true);
  src=first.key(0,0.2);
  src=(await scene(src,0.5,shots)).key(0,0.8);
  assert.ok(src.includes(producer));
  assert.equal(await render(src,0.25),'<svg><circle r="2" opacity="0.5"/><circle r="2"/>1</svg>');
  assert.equal(await render(src,1),'<svg><circle r="2"/><circle r="2"/>1</svg>');
  const second=await scene(src,1,shots);
  assert.equal(second.tracks.length,0);
  src=second.key(0,0.4);
  assert.equal(await render(src,2),'<svg><circle r="2" opacity="0.4"/><circle r="2"/>1</svg>');
  assert.equal(await render(src,0),'<svg><circle r="2" opacity="0.2"/><circle r="2"/>1</svg>');
  assert.deepEqual((await scene(src,0,shots)).tracks[0].keyframes.map(k=>k.time),[0,0.5]);
});

test('cached indexed output is modified at its render reference, not its module initializer',async()=>{
  let src='const row=Array.from({length:2},(_,i)=>`<circle r="${i+1}"/>`).join(""); '+
    'export const frameSVG=seconds=>"<svg>"+row+"</svg>"';
  src=(await scene(src)).key(1,0.1);
  src=(await scene(src,1)).key(1,0.9);
  assert.equal(await render(src,0.5),'<svg><circle r="1"/><circle r="2" opacity="0.5"/></svg>');
  assert.deepEqual((await scene(src)).tracks.map(t=>t.layerId),['node1']);
});

test('a conditional takes its clock from the selected reference to a shared constant',async()=>{
  let src='function draw(){return `<circle r="1"/>`} const dot=draw(); '+
    'export const frameSVG=phase=>`<svg>${phase<1?dot:dot}</svg>`';
  src=(await scene(src)).key(0,0.2);
  assert.equal((await scene(src,1)).tracks.length,0);
  src=(await scene(src,1)).key(0,0.8);
  assert.equal(await render(src,0),'<svg><circle r="1" opacity="0.2"/></svg>');
  assert.equal(await render(src,1),'<svg><circle r="1" opacity="0.8"/></svg>');
});

test('a verified object cache read keeps the initializer intact and samples only its consuming expression',async()=>{
  const src='function draw(){return `<circle r="1"/>`} const cache={mark:draw()}; '+
    'export function frameSVG(seconds){return `<svg>${cache.mark}</svg>`}';
  const one=await scene(src);
  const caps=one.caps(0);
  assert.ok(caps.runtime && caps.modify && caps.persist);
  assert.equal(caps.createTrack,true);
  const keyed=one.key(0,0.2);
  assert.match(await render(keyed,0),/opacity="0.2"/);
  assert.ok(keyed.includes('const cache={mark:draw()}'));
  const changed=one.apply(planner.attributes(one.select(0),{opacity:0.2}));
  assert.equal(await render(changed,1),'<svg><circle r="1" opacity="0.2"/></svg>');
  const scoped=await scene(src,0,shots);
  assert.equal(scoped.caps(0).runtime,true);
  const local=scoped.apply(planner.attributes(scoped.select(0),{opacity:0.2}));
  assert.match(await render(local,.5),/opacity="0.2"/);
  assert.equal(await render(local,2),await render(src,2));
});

function smil(src) {
  const entry='drawing.svg',draft={files:{[entry]:src},originTable:[]};
  traceDocument(draft,entry,'data-trace');
  const {index}=draft.originTable.find(e=>e.tag==='circle');
  const state=bind(src,entry,draft,[{tag:'circle',runtime:true,id:'ball',origin:{index,revision:1}}],1);
  const {sourceLocation,keyframes}=state.tracks[0];
  const plan=opts=>state.plan(0,{mechanism:'svgSMIL',sourceLocation,...opts});
  return {plan,keyframes,edit:opts=>state.apply(plan(opts))};
}

test('SMIL leaves unselected curves intact and refuses a mixed discrete/continuous mode',()=>{
  let src='<svg><circle r="3"><animate attributeName="opacity" values=".1;.6;.2" begin="1s" dur="4s" '+
    'keyTimes="0;.5;1" calcMode="spline" keySplines=".8 0 1 1;0 0 .123456789 1" fill="freeze"/></circle></svg>';
  const ids=smil(src).keyframes.slice(0,-1).map(k=>k.id);
  src=smil(src).edit({action:'update',keyframeId:ids[0],value:0.3});
  src=smil(src).edit({action:'setEase',keyframeId:ids[0],outInterp:'linear'});
  assert.ok(src.includes('keySplines="0 0 1 1;0 0 .123456789 1"'));
  const state=smil(src);
  assert.equal(state.keyframes[0].outInterp,'linear');
  assert.equal(state.keyframes[1].inInterp,'linear');
  assert.deepEqual(state.keyframes[1].bezierSpline,[0,0,0.123456789,1]);
  const mixed=state.plan({action:'setEase',keyframeId:ids[0],outInterp:'hold'});
  assert.equal(mixed.ok,false);
  assert.match(mixed.reason,/选择所有出段/);
  src=state.edit({action:'setEase',keyframeIds:ids,outInterp:'hold'});
  assert.match(src,/calcMode="discrete"/);
  src=smil(src).edit({action:'setEase',keyframeIds:ids,outInterp:'linear'});
  assert.match(src,/calcMode="linear"/);
  assert.doesNotMatch(src,/keySplines=/);
  assert.deepEqual(smil(src).keyframes.map(k=>[k.time,k.rawValue]),[[1,'0.3'],[3,'.6'],[5,'.2']]);
});

test('SMIL preserves implicit stops when changing mode and protects a discrete tail',()=>{
  const src='<svg><circle><animate attributeName="opacity" values="0;.7;1" begin="1s" dur="6s" '+
    'repeatCount="2" fill="freeze"/></circle></svg>';
  const state=smil(src);
  const ids=state.keyframes.slice(0,-1).map(k=>k.id);
  const held=state.edit({action:'setEase',keyframeIds:ids,outInterp:'hold'});
  assert.deepEqual(smil(held).keyframes.map(k=>k.time),[1,4,7]);
  assert.match(held,/repeatCount="2" fill="freeze"/);
  const implicit=smil(src.replace('dur=', 'calcMode="discrete" dur='));
  assert.deepEqual(implicit.keyframes.map(k=>k.time),[1,3,5]);
  assert.match(implicit.plan({action:'setEase',keyframeIds:ids,outInterp:'linear'}).reason,/截断末帧/);
});

test('JS selection and shot bounds apply to all changed stops before creating a patch',async()=>{
  const source='export function frameSVG(elapsed){return `<svg><circle r="5"/></svg>`}';
  const first=await scene(source,0,shots);
  assert.equal(first.plan(0,{time:1,value:.8}).ok,false);
  let src=first.key(0,.2);
  src=(await scene(src,.5,shots)).key(0,.6);
  const state=await scene(src,.5,shots);
  const [a,b]=state.tracks[0].keyframes.map(k=>k.id);
  const rejected=[
    {action:'copy',keyframeIds:[a,b],time:.5},
    {action:'batchMove',keyframeIds:[a,b],deltaTime:.5},
    {action:'batchMove',keyframeId:a,deltaTime:-.1},
    {action:'move',keyframeId:b,time:1},
    {action:'move',keyframeId:b,time:0},
    {action:'update',value:.5,keyframeId:a,keyframeIds:[b]},
    {action:'update',value:.5,keyframeIds:[a,b]},
    {action:'setEase',keyframeIds:[],outInterp:'hold'},
    {action:'timeReverse',keyframeIds:[b]}
  ];
  for (const action of ['copy','delete','setEase','batchMove']) {
    for (const invalid of [[a,'gone'],[a,a],[a,null]]) rejected.push({action,keyframeIds:invalid,time:.3,deltaTime:.2,outInterp:'hold'});
  }
  for (const request of rejected) {
    const result=state.plan(0,request);
    assert.equal(result.ok,false,JSON.stringify(request));
    assert.equal(result.edits,undefined);
  }
  const updated=state.apply(state.plan(0,{action:'update',value:.9,keyframeIds:[b]}));
  assert.match(await render(updated,0),/opacity="0.2"/);
  assert.match(await render(updated,.5),/opacity="0.9"/);
  assert.equal(await render(updated,1),await render(source,1));
});
