'use strict';

const {test}=require('node:test');
const assert=require('node:assert/strict');
const layer=require('../layer-ops.cjs');
const {applyRanges,resolveBinding}=require('../source-translator.cjs');
layer.setTemplateParser(require('../runtime/node_modules/acorn'));

const entry='scene.mjs';
const shot={id:'first',start:0,end:1};
function input(src,tags,scope) {
  const files={[entry]:src};
  const sourceHints=Object.fromEntries(tags.map(tag=>{
    const start=src.indexOf('<'+tag);
    const end=layer.findOpeningTagEnd(src,start).openEnd;
    const binding=resolveBinding({files,entry,sourceHint:{file:entry,start,end},tag});
    assert.equal(binding.kind,'tag');
    return [tag,{...binding,window:scope}];
  }));
  return {files,sourceHints,layerIds:tags,layerId:tags[0],groupId:'group',direction:'up'};
}

async function replay(args,plan) {
  assert.ok(plan.ok,plan.reason);
  const src=applyRanges(args.files[entry],plan.edits,entry);
  const {frameSVG}=await import('data:text/javascript;base64,'+Buffer.from(src).toString('base64'));
  return frameSVG;
}

test('movement carries the entire conditional interpolation, preserving disappearance and re-entry',async()=>{
  const src='export function frameSVG(t){return `<svg>${t<1?`<circle r="1"/>`:""}<rect width="2"/></svg>`}';
  const args=input(src,['circle','rect']);
  for (const operation of [layer.planGroupLayers,layer.planReorderLayer]) {
    const draw=await replay(args,operation(args));
    assert.match(draw(0),/<circle/);
    assert.doesNotMatch(draw(2),/<circle/);
    assert.match(draw(2),/<rect/);
    assert.match(draw(0.4),/<circle/);
    if (operation===layer.planReorderLayer) assert.ok(draw(0).indexOf('<rect')<draw(0).indexOf('<circle'));
    else assert.match(draw(0),/<g id="group">/);
  }
});

test('shared SVG template edits stay in the selected half-open shot, including the original local expression',async()=>{
  const src='export const frameSVG=seconds=>`<svg><circle r="${seconds+1}"/><rect width="2"/><g><path/></g></svg>`';
  const original=(await import('data:text/javascript;base64,'+Buffer.from(src).toString('base64'))).frameSVG;
  for (const [op,tags,options,pattern] of [
    [layer.planDeleteLayers,['circle'],{},/^<svg><rect/],
    [layer.planDuplicateLayers,['circle'],{},/<circle r="1.5"\/>\s*<circle r="1.5"\/>/],
    [layer.planGroupLayers,['circle','rect'],{},/<g id="group">\s*<circle r="1.5"/],
    [layer.planUngroupLayer,['g'],{groupId:'g'},/<rect width="2"\/><path\/>/],
    [layer.planReorderLayer,['circle'],{},/^<svg><rect width="2"\/><circle r="1.5"/],
    [layer.planReorderLayer,['circle'],{targetIndex:2},/<\/g><circle r="1.5"/],
    [layer.planReorderLayer,['circle','g'],{targetParentId:'g'},/<g><path\/>\s*<circle r="1.5"/]
  ]) {
    const args={...input(src,tags,shot),...options};
    const draw=await replay(args,op(args));
    for (const time of [1,2,0.5,0,3.25,0.5]) {
      if (time>=1) assert.equal(draw(time),original(time),op.name);
      else if (time===0.5) assert.match(draw(time),pattern,op.name);
      else assert.notEqual(draw(time),original(time),op.name);
    }
  }
});

test('ambiguous branch moves and reassigned entry clocks decline persistence',()=>{
  const args=input('export function frameSVG(s){return `<svg>${s<1?`<circle/>`:`<path/>`}<rect/></svg>`}', ['circle','rect']);
  for (const op of [layer.planGroupLayers,layer.planReorderLayer])
    assert.throws(()=>op(args),{code:'UNBOUND_STRUCTURE'});
  const unstable=input('export function frameSVG(s){s-=1;return `<svg><rect/></svg>`}', ['rect'],shot);
  assert.throws(()=>layer.planDeleteLayers(unstable),{code:'UNBOUND_STRUCTURE'});
});

test('quoted JS strings escape group labels and preserve the other scene',async()=>{
  const args=input("export function frameSVG(sec){return '<svg><rect/><circle/></svg>'}", ['rect','circle'],shot);
  const draw=await replay(args,layer.planGroupLayers({...args,groupLabel:"it's blue"}));
  assert.match(draw(0.5),/data-label="it's blue"/);
  assert.equal(draw(2),'<svg><rect/><circle/></svg>');
});

test('only active sibling positions count when reordering inside a later branch',async()=>{
  const src='export function frameSVG(s){return `<svg>${s<1?`<path/><line/>`:`<rect/><circle/>`}</svg>`}';
  const args={...input(src,['rect','circle']),targetIndex:1};
  args.liveHints=Object.values(args.sourceHints);
  const draw=await replay(args,layer.planReorderLayer(args));
  assert.equal(draw(2),'<svg><circle/><rect/></svg>');
  assert.equal(draw(0),'<svg><path/><line/></svg>');
});

test('an opaque generated sibling cannot be skipped by swapping surrounding tags',()=>{
  const src='function middle(){return "<path/>"} export function frameSVG(s){return `<svg><rect/>${middle()}<circle/></svg>`}';
  const args=input(src,['rect','circle']);
  const start=src.lastIndexOf('middle()');
  args.liveHints=[...Object.values(args.sourceHints),{file:entry,start:src.indexOf('<path'),calls:[{file:entry,start,end:start+8}]}];
  assert.throws(()=>layer.planReorderLayer(args),{code:'UNBOUND_STRUCTURE'});
});

test('vector boolean output and optional removals share a single shot boundary',async()=>{
  const {planBooleanOp}=require('../vector-ops.cjs');
  const src='export function frameSVG(song){return `<svg><rect/><circle/></svg>`}';
  const args=input(src,['rect','circle'],shot);
  for (const keepOriginals of [true,false]) {
    const plan=planBooleanOp({...args,sourceIds:args.layerIds,resultId:'merged',resultPathD:'M0 0L4 4Z',keepOriginals});
    const draw=await replay(args,plan);
    assert.match(draw(0),/<path id="merged"/);
    assert.equal(draw(0).includes('<rect/><circle/>'),keepOriginals);
    assert.equal(draw(1),'<svg><rect/><circle/></svg>');
  }
});

test('moving markup does not swap arbitrary evaluation order or step over a latent consumer',()=>{
  for (const x of ['++counter','Math.random()','factory()']) {
    const src='let counter=0;const factory=()=>++counter;export function frameSVG(t){'+
      'return `<svg><circle cx="${'+x+'}"/><rect x="${counter++}"/></svg>`}';
    const args=input(src,['circle','rect']);
    assert.throws(()=>layer.planReorderLayer(args),{code:'UNBOUND_STRUCTURE'});
  }
  const src='export function frameSVG(t){return `<svg><circle cx="${t*2}"/>'+
    '${t>4?`<path d="M1 1"/>`:""}<rect width="3"/></svg>`}';
  const args=input(src,['circle','rect']);
  assert.throws(()=>layer.planReorderLayer({...args,liveHints:Object.values(args.sourceHints)}),{code:'UNBOUND_STRUCTURE'});
});
