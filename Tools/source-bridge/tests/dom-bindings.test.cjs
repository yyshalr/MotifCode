'use strict';
const {command}=require('../operation-planner.cjs');

const test = require('node:test');
const assert = require('node:assert/strict');
const {runInNewContext} = require('node:vm');
const acorn = require('../runtime/node_modules/acorn');
const {traceDocument,bindFrame} = require('../frame-evidence.cjs');
const {instrumentSnapshotFiles} = require('../runtime/poc/origin-tracer.cjs');
const {attributes} = require('../operation-planner.cjs');
const {applyRanges} = require('../source-translator.cjs');
const {inspectAnimations}=require('../frame-evidence.cjs');
const {planEditAnimationKeyframe}=require('../operation-planner.cjs');

const create = "const ns='http://www.w3.org/2000/svg';const box=document.createElementNS(ns,'rect');";
function inspect(source, file='art.js') {
  const files = {[file]:source};
  const traced = instrumentSnapshotFiles(files,'data-origin');
  traceDocument(traced,file,'data-origin');
  const selected = traced.originTable.find(e=>e.dom?.name==='box');
  assert.ok(selected);
  const session = {project:{workspace:{files,revision:'r'},entry:file},originTable:traced.originTable};
  const node = {id:'one',tag:'rect',runtime:true,origin:{index:selected.index,revision:'r'}};
  bindFrame(session,{nodes:[node],revision:'r',time:0.5});
  const {evidence} = command(session,'property.inspect',{layerId:'one'});
  const state = {files,entry:file,acorn,frame:session.frame};
  const tracks = inspectAnimations(state).rawTracks;
  const edit = input=>planEditAnimationKeyframe({...state,payload:{evidence,frame:session.frame,
    layerId:'one',propertyKey:'opacity',...input}});
  return {evidence,trace:traced.files[file],tracks,edit};
}

function patch(source,plan) {
  assert.ok(plan.ok,plan.reason);
  return applyRanges(source,plan.edits,plan.edits[0].file);
}

test('a reference to a created node survives property and matrix edits without authored markup',()=>{
  const source = create+"box.setAttribute('x',12);box.setAttribute('transform','scale(2)');";
  const {evidence,trace}=inspect(source);
  const ctx={document:{createElementNS(){return {setAttribute(k,v){this[k]=v;}};}}};
  const box=runInNewContext(trace+'\nbox',ctx);
  assert.equal(ctx['data-origin'].get(box),String(evidence.hint.origin.index));
  assert.equal(box['data-origin'],undefined);
  const draft=patch(source,attributes(evidence,{x:8,opacity:.75},{prependTransform:'translate(3 4)'}));
  const result=runInNewContext(draft+'\nbox',{document:ctx.document});
  assert.equal(result.x,'8');
  assert.equal(result.opacity,'0.75');
  assert.equal(result.transform,'translate(3 4) scale(2)');
  const converted=patch(draft,attributes(inspect(draft).evidence,{d:'M1 1L2 2'},{convertToPath:true}));
  assert.match(converted,/createElementNS\(ns,"path"\)/);
  assert.doesNotMatch(converted,/setAttribute\(['"]x/);
  assert.doesNotMatch(converted,/data-origin/);
});

test('an inline script can add, update and remove actual SMIL stops without replacing a computed assignment',()=>{
  const file='page.html';
  let html='<svg></svg><script>'+create+"box.setAttribute('opacity',Math.random());</script>";
  assert.equal(attributes(inspect(html,file).evidence,{opacity:1}).ok,false);
  for (const [time,value] of [[0.5,0.3],[1.5,0.8]]) {
    const {edit,tracks}=inspect(html,file);
    html=patch(html,edit({time,value,mechanism:tracks[0]?.mechanism}));
    assert.ok(html.includes("box.setAttribute('opacity',Math.random())"));
  }
  const {edit,tracks}=inspect(html,file);
  assert.deepEqual(tracks[0].keyframes.map(k=>[k.time,k.rawValue]),[[0.5,'0.3'],[1.5,'0.8']]);
  const result=patch(html,edit({action:'delete',mechanism:'svgSMIL',keyframeIds:tracks[0].keyframes.map(k=>k.id)}));
  assert.doesNotMatch(result,/insertAdjacentHTML|animate/);
  assert.equal(inspect(result,file).tracks.length,0);
});

test('a conditional or repeated writer only disables changes to its affected property',()=>{
  const source=create+"box.setAttribute('x',0); function draw(seconds){box.setAttribute('x',seconds*4);}";
  const {evidence}=inspect(source);
  assert.equal(attributes(evidence,{x:2}).ok,false);
  assert.equal(attributes(evidence,{y:2}).ok,true);
  assert.equal(instrumentSnapshotFiles({'a.js':'function make(){'+create+'return box;}'}).originTable.filter(e=>e.dom).length,0);
});

test('observes an optional WAAPI result only when the call ran, without breaking null propagation',()=>{
  for (const call of ['target?.animate([],1000)','target.animate?.([],1000)','target?.animate([],1000).pause()']) {
    const file='animation.mjs';
    const source='globalThis.out='+call;
    const traced=instrumentSnapshotFiles({[file]:source},'data-origin');
    traceDocument(traced,file,'data-origin');
    class Animation { pause(){this.stopped=true;} }
    const effect=new Animation();
    const context={target:{animate(){return effect}},Animation};
    runInNewContext(traced.files[file],context);
    if (!call.endsWith('.pause()')) {
      assert.equal(context.out,effect);
      const hit=context['data-origin-effects']?.get(effect);
      assert.equal(hit?.start,source.indexOf('target'));
    }
    const empty={target:call.startsWith('target?.')?null:{},Animation};
    runInNewContext(traced.files[file],empty);
    assert.equal(empty.out,undefined);
    assert.equal(empty['data-origin-effects'],undefined);
  }
});
