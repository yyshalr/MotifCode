'use strict';

const {test}=require('node:test');
const assert=require('node:assert/strict');
const {mkdtempSync,writeFileSync,rmSync}=require('node:fs');
const {tmpdir}=require('node:os');
const {join}=require('node:path');
const {pathToFileURL}=require('node:url');
const acorn=require('../runtime/node_modules/acorn');
const {instrumentSnapshotFiles}=require('../runtime/poc/origin-tracer.cjs');
const {sourceHint,resolveBinding,planAttributes,applyRanges}=require('../source-translator.cjs');
const {inspectAnimations}=require('../frame-evidence.cjs');
const {planEditAnimationKeyframe}=require('../operation-planner.cjs');
require('../layer-ops.cjs').setTemplateParser(acorn);

const entry='index.mjs';
async function render(files,time=3) {
  const root=mkdtempSync(join(tmpdir(),'source-binding-'));
  try {
    for (const [file,text] of Object.entries(files)) writeFileSync(join(root,file),text);
    const module=await import(pathToFileURL(join(root,entry)).href);
    return module.frameSVG(time);
  } finally {
    rmSync(root,{recursive:true,force:true});
  }
}

async function locate(files,tag,index=0) {
  const traced=instrumentSnapshotFiles(files,'data-trace');
  const svg=await render(traced.files);
  assert.equal(svg.replace(/ data-trace(?:-peer)?="[\d:]+"/g,''),await render(files));
  const selected=[...svg.matchAll(new RegExp('<'+tag+'[\\s/>][^<>]*','g'))][index][0];
  const [origin,...callsiteIndices]=selected.match(/ data-trace="([\d:]+)"/)[1].split(':').map(Number);
  const iterationIndex=Number(selected.match(/ data-trace-peer="(\d+)"/)?.[1]);
  const session={project:{workspace:{files,revision:1}},originTable:traced.originTable};
  const hint=sourceHint(session,{sourceOrigin:{index:origin,callsiteIndices,iterationIndex,revision:1}});
  const binding=resolveBinding({files,entry,sourceHint:hint,tag});
  return {binding,keys:[hint.origin,...hint.calls].map(hit=>hit.stableKey)};
}

function apply(files,plan) {
  assert.ok(plan.ok,plan.reason);
  const result={...files};
  for (const file of new Set(plan.edits.map(e=>e.file)))
    result[file]=applyRanges(files[file],plan.edits.filter(e=>e.file===file),file);
  return result;
}

function motion(files,binding,options) {
  const payload={layerId:'rendered',propertyKey:'opacity',time:3,evidence:{binding},...options};
  return apply(files,planEditAnimationKeyframe({files,entry,acorn,payload}));
}

const modules={
  [entry]:"import {stanza} from './scene.mjs'; export function frameSVG(seconds){return '<svg>'+stanza(seconds-2)+'</svg>'}",
  'scene.mjs':"import {draw as paint} from './art.mjs'; export function stanza(local){ return (local>=0?paint(local):'') + paint(local+10) }",
  'art.mjs':'export const draw=offset=>`<g transform="translate(${offset} 0)"><g><path d="M0 1"/></g></g>`'
};

test('cross-file instance edits bind at the caller and use the entry clock without baking local motion',async()=>{
  let files=modules;
  const {keys}=await locate(files,'g');
  for (const opacity of [0.2,0.8]) {
    const {binding}=await locate(files,'g');
    assert.equal(binding.file,'scene.mjs');
    files=apply(files,planAttributes({files,binding,attributes:{opacity}}));
    assert.match(await render(files),new RegExp('translate\\(1 0\\)" opacity="'+opacity+'"'));
    assert.deepEqual((await locate(files,'g')).keys,keys);
  }
  for (const [time,value] of [[2,0.25],[4,0.75]])
    files=motion(files,(await locate(files,'g')).binding,{time,value});
  const {binding}=await locate(files,'g');
  assert.equal(planAttributes({files,binding,attributes:{opacity:0.9}}).ok,false);
  files=motion(files,binding,{propertyKey:'transform',value:'translate(8 0)'});
  assert.equal(files['art.mjs'],modules['art.mjs']);
  assert.match(await render(files),/transform="translate\(8 0\) translate\(1 0\)" opacity="0.5"/);
  assert.match(await render(files,4),/translate\(8 0\) translate\(2 0\)/);
  assert.equal(await render(files,1),await render(modules,1));
  assert.deepEqual((await locate(files,'g')).keys,keys);
  const {tracks}=inspectAnimations({files,entry,acorn});
  for (const track of tracks)
    files=motion(files,(await locate(files,'g')).binding,{action:'delete',propertyKey:track.propertyKey,keyframeIds:track.keyframes.map(k=>k.id)});
  assert.equal(await render(files),(await render(modules)).replace('translate(1 0)"','translate(1 0)" opacity="0.8"'));
});

test('a dynamic template attribute survives insertion and deletion of an overlay',async()=>{
  const original={[entry]:'export const frameSVG=phase=>`<svg><rect opacity="${phase / 6}"/></svg>`'};
  const files=motion(original,(await locate(original,'rect')).binding,{value:0.4});
  assert.match(await render(files),/opacity="0.4"/);
  const {tracks}=inspectAnimations({files,entry,acorn});
  const restored=motion(files,(await locate(files,'rect')).binding,{action:'delete',keyframeId:tracks[0].keyframes[0].id});
  assert.equal(await render(restored,1),await render(original,1));
});

test('integer range iteration separates siblings without collecting unrelated paths',async()=>{
  const files={[entry]:`function dot(i){return \`<circle r="\${i}"/>\`}
    function bar(i){return \`<path d="M0 \${i}"/>\`}
    const times=(n,fn)=>Array.from({length:n},(_,index)=>fn(index)).join('');
    function marks(n) {return times(n,i=>i%2?dot(i):bar(i))}
    export function frameSVG(second){return '<svg>'+marks(5)+bar(9)+'</svg>'}`};
  const {binding}=await locate(files,'path',1);
  assert.equal(binding.iterationIndex,2);
  assert.equal(binding.size,5);
  const edited=apply(files,planAttributes({files,binding,attributes:{d:'M4 8'}}));
  assert.equal(await render(edited),(await render(files)).replace('M0 2','M4 8'));
  assert.equal((await locate(files,'path',3)).binding.iterationIndex,undefined);
});

test('ordinary map and conditional outputs do not infer identity from position',async()=>{
  const files={[entry]:'export function frameSVG(sec){return `<svg>${[sec,3,2].sort().map(v=>`<rect x="${v}"/>`).join("")}</svg>`}'};
  assert.equal((await locate(files,'rect')).binding,null);
});

test('P0-06 an imported unnamed sequence is patched at its data declaration with its comments intact',async()=>{
  const library='export const opacity=[{time:0, value:.2,},/* keep */ {time:1,value:.93,},];\n'+
    'export const at=(points,t)=>points.findLast(p=>p.time<=t).value;';
  const renderer="import {opacity as levels, at as sample} from './art.mjs';\n"+
    'export function frameSVG(seconds){return `<svg><rect id="a" opacity="${sample(levels,seconds)}"/></svg>`}';
  const files={[entry]:renderer,'art.mjs':library};
  const {tracks}=inspectAnimations({files,entry,acorn});
  assert.equal(tracks.length,1);
  assert.equal(tracks[0].sourceLocation.file,'art.mjs');
  assert.equal(tracks[0].propertyKey,'opacity');
  const edited=apply(files,planEditAnimationKeyframe({files,entry,acorn,payload:{
    layerId:'a',propertyKey:'opacity',action:'update',keyframeId:tracks[0].keyframes[1].id,value:.56
  }}));
  assert.equal(edited[entry],renderer);
  assert.equal(edited['art.mjs'],library.replace('value:.93','value:0.56'));
  assert.equal(await render(edited,0),await render(files,0));
  assert.match(await render(edited,1),/opacity="0.56"/);
});

test('P0-06 removing a composed sequence cannot erase the author expression wrapping its value',async()=>{
  let files=motion(modules,(await locate(modules,'g')).binding,{time:2,value:.25});
  const file='scene.mjs';
  const added=files[file];
  files={...files,[file]:added.replace('__svgEditSample())}, null, false)', '__svgEditSample()) + local/100}, null, false)')};
  assert.notEqual(files[file],added);
  const [track]=inspectAnimations({files,entry,acorn}).tracks;
  if (!track) return;
  const {binding}=await locate(files,'g');
  const plan=planEditAnimationKeyframe({files,entry,acorn,payload:{layerId:'rendered',propertyKey:'opacity',
    time:2,action:'delete',keyframeId:track.keyframes[0].id,evidence:{binding}}});
  if (plan.ok) assert.match(apply(files,plan)[file],/local\/100/);
});
