'use strict';

const {test} = require('node:test');
const assert = require('node:assert/strict');
const {instrumentSnapshotFiles} = require('../runtime/poc/origin-tracer.cjs');
const {traceDocument} = require('../frame-evidence.cjs');
const {applyRanges,planAttributes,traceConversions} = require('../source-translator.cjs');
const {anchors,rebase} = require('../origin-ledger.cjs');
const layers = require('../layer-ops.cjs');
layers.setTemplateParser(require('../runtime/node_modules/acorn'));

function trace(text,file='art.svg',aliases={}) {
  const files = {[file]:text};
  const snapshot = instrumentSnapshotFiles(files,'data-trace');
  traceDocument(snapshot,file,'data-trace');
  traceConversions(snapshot,'data-trace');
  const table = snapshot.originTable;
  anchors(table,files,aliases);
  return {files,file,table,aliases};
}

function edit(state,plan) {
  assert.ok(plan.ok,plan.reason);
  const {file,files,table} = state;
  const next = applyRanges(files[file],plan.edits,file);
  const draft = trace(next,file,state.aliases);
  const aliases = rebase(table,draft.table,files,new Map([[file,plan.edits]]));
  const reopened = trace(next,file,JSON.parse(JSON.stringify(aliases)));
  assert.deepEqual(reopened.table.map(key),draft.table.map(key),'reopening changed an anchor');
  return reopened;
}

const key = item=>item.stableKey;
const tags = (state,tag)=>state.table.filter(item=>item.tag===tag);
const hint = item=>({...item,kind:'tag'});

test('document fingerprints stay bounded and distinguish duplicate IDs and their children',()=>{
  const svg = '<svg>'+'<g>'.repeat(120)+'<g id="dup"><path/></g>'.repeat(2)+'</g>'.repeat(120)+'</svg>';
  for (const file of ['a.svg','a.html']) {
    const snapshot = {files:{[file]:svg},originTable:[]};
    traceDocument(snapshot,file,'data-evidence');
    const keys = snapshot.originTable.map(key);
    assert.equal(keys.length,125);
    assert.equal(new Set(keys).size,keys.length);
    assert.ok(keys.every(value=>value.length===64));
    assert.equal(snapshot.files[file].replace(/ data-evidence="\d+"/g,''),svg);
  }
});

test('an inserted ancestor never takes the displaced node or its descendant identities',()=>{
  const state = trace('<svg><g><path/></g></svg>');
  const group = tags(state,'g')[0];
  const next = edit(state,{ok:true,edits:[
    {start:group.start,end:group.start,after:'<g>'},
    {start:group.elementEnd,end:group.elementEnd,after:'</g>'}
  ]});
  const [parent,child] = tags(next,'g');
  assert.notEqual(key(parent),key(group));
  assert.equal(key(child),key(group));
  assert.deepEqual(tags(next,'path').map(key),tags(state,'path').map(key));
});

test('reorder transports two byte-identical subtrees by source span, never by contents',()=>{
  const state = trace('<svg><g><path/></g><g><path/></g><g><rect/></g></svg>');
  const [a,b,c] = tags(state,'g');
  const next = edit(state,layers.planReorderLayer({files:state.files,sourceHints:{moving:hint(a)},
    layerId:'moving',targetIndex:2}));
  assert.deepEqual(tags(next,'g').map(key),[b,c,a].map(key));
  assert.deepEqual(tags(next,'path').map(key),tags(state,'path').map(key).reverse());
  const again = edit(next,layers.planReorderLayer({files:next.files,sourceHints:{target:hint(tags(next,'g')[0])},
    layerId:'target',direction:'up'}));
  assert.deepEqual(tags(again,'g').map(key),[c,b,a].map(key));
});

test('an explicit permutation can move identities even when the document bytes stay identical',()=>{
  const state = trace('<svg><path/><path/></svg>');
  const [a,b] = tags(state,'path');
  const swapped = edit(state,layers.planReorderLayer({files:state.files,sourceHints:{a:hint(a)},
    layerId:'a',direction:'up'}));
  assert.deepEqual(swapped.files,state.files);
  assert.deepEqual(tags(swapped,'path').map(key),[key(b),key(a)]);
});

test('delete and recreate an identical sibling without reviving a retired key',()=>{
  const state = trace('<svg><rect/><rect/></svg>');
  const [a,b] = tags(state,'rect');
  const single = edit(state,layers.planDeleteLayers({files:state.files,sourceHints:{a:hint(a)},layerIds:['a']}));
  assert.deepEqual(tags(single,'rect').map(key),[key(b)]);
  const at = tags(single,'rect')[0].start;
  const pair = edit(single,{ok:true,edits:[{start:at,end:at,after:'<rect/>'}]});
  assert.deepEqual(pair.files,state.files);
  const [created,survivor] = tags(pair,'rect');
  assert.equal(key(survivor),key(b));
  assert.ok(![key(a),key(b)].includes(key(created)));
});

test('group and ungroup identical anonymous siblings, then move them into another parent',()=>{
  const state = trace('<svg>\n  <rect/>\n  <rect/>\n  <g></g>\n</svg>');
  const [a,b] = tags(state,'rect');
  const grouped = edit(state,layers.planGroupLayers({files:state.files,sourceHints:{a:hint(a),b:hint(b)},
    layerIds:['b','a'],groupId:'group'}));
  assert.deepEqual(tags(grouped,'rect').map(key),[a,b].map(key));
  const [group,target] = tags(grouped,'g');
  assert.equal(key(target),key(tags(state,'g')[0]));
  const moved = edit(grouped,layers.planReorderLayer({files:grouped.files,
    sourceHints:{group:hint(group),target:hint(target)},layerId:'group',targetParentId:'target'}));
  assert.deepEqual(tags(moved,'g').map(key),[target,group].map(key));
  assert.deepEqual(tags(moved,'rect').map(key),[a,b].map(key));
  const restored = edit(moved,layers.planUngroupLayer({files:moved.files,
    sourceHints:{group:hint(tags(moved,'g')[1])},groupId:'group'}));
  assert.deepEqual(tags(restored,'rect').map(key),[a,b].map(key));
  assert.deepEqual(tags(restored,'g').map(key),[key(target)]);
});

test('ungrouping never passes the removed wrapper identity to the first child',()=>{
  const state = trace('<svg><g><g><rect/></g></g></svg>');
  const [parent,child] = tags(state,'g');
  const next = edit(state,layers.planUngroupLayer({files:state.files,
    sourceHints:{outer:hint(parent)},groupId:'outer'}));
  assert.deepEqual(tags(next,'g').map(key),[key(child)]);
  assert.deepEqual(tags(next,'rect').map(key),tags(state,'rect').map(key));
});

test('property changes and path conversion keep the source identity, not the anonymous ordinal',()=>{
  const state = trace('<svg><circle cx="6" cy="7" r="3"/><path/></svg>');
  const circle = tags(state,'circle')[0];
  const changed = edit(state,planAttributes({files:state.files,entry:state.file,binding:hint(circle),
    attributes:{opacity:'0.5'}}));
  assert.equal(key(tags(changed,'circle')[0]),key(circle));
  const converted = edit(changed,planAttributes({files:changed.files,entry:changed.file,
    binding:hint(tags(changed,'circle')[0]),convertToPath:true,attributes:{d:'M1 2L3 4'}}));
  assert.deepEqual(tags(converted,'path').map(key),[key(circle),key(tags(state,'path')[0])]);
});

test('two identical function calls in disjoint branches remain distinct through instance wrapping',()=>{
  const state = trace("function draw(){return '<rect/>'} export function frameSVG(clock){return clock<1?draw():draw()}",
    'scene.mjs');
  const calls = value=>value.table.filter(item=>item.kind==='call' && item.callee==='draw');
  const [a,b] = calls(state);
  assert.notEqual(key(a),key(b));
  const next = edit(state,planAttributes({files:state.files,entry:state.file,
    binding:{...b,kind:'instance',tag:'rect'},attributes:{opacity:'0.4'}}));
  assert.deepEqual(calls(next).map(key),[key(a),key(b)]);
  for (const call of calls(next)) assert.equal(key(next.table[call.index+1]),key(call));
  assert.deepEqual(tags(next,'rect').map(key),tags(state,'rect').map(key));
});
