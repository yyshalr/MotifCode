'use strict';
const {command}=require('../operation-planner.cjs');

const {test}=require('node:test');
const assert=require('node:assert/strict');
const {readFileSync}=require('node:fs');
const {join}=require('node:path');
const layer=require('../layer-ops.cjs');
const {applyRanges}=require('../source-translator.cjs');
const {instrumentSnapshotFiles}=require('../runtime/poc/origin-tracer.cjs');
const {traceDocument,bindFrame}=require('../frame-evidence.cjs');
const {capabilities,transform}=require('../operation-planner.cjs');
layer.setTemplateParser(require('../runtime/node_modules/acorn'));

async function render(src,t) {
  return (await import('data:text/javascript,'+encodeURIComponent(src))).frameSVG(t);
}

function bind(files,entry,table,nodes,selected=0) {
  const session={project:{entry,workspace:{files,revision:1}},validateEdits:true,originTable:table};
  bindFrame(session,{nodes,revision:1,time:0});
  return command(session,'edit.transform',{objectId:nodes[selected].id}).evidence;
}

function svg(src,selected=0) {
  const entry='scene.svg',files={[entry]:src};
  const draft={originTable:[],files:{...files}};
  traceDocument(draft,entry,'data-test');
  const nodes=draft.originTable.filter(e=>e.tag!=='svg').map(e=>({
    tag:e.tag,runtime:true,id:'node'+e.index,origin:{index:e.index,revision:1}
  }));
  return bind(files,entry,draft.originTable,nodes,selected);
}

async function script(src,selected=0) {
  const entry='scene.mjs',files={[entry]:src};
  const draft=instrumentSnapshotFiles(files,'data-test');
  const traced=await render(draft.files[entry],0);
  const nodes=[...traced.matchAll(/<g\b[^>]* data-test="([\d:]+)"/g)].map(([,marker],i)=>{
    const [index,...callsiteIndices]=marker.split(':').map(Number);
    return {tag:'g',runtime:true,id:'node'+i,origin:{index,callsiteIndices,revision:1}};
  });
  return bind(files,entry,draft.originTable,nodes,selected);
}

function edit(ev,params) {
  const result=transform(ev,params);
  assert.ok(result.ok,result.reason);
  return applyRanges(ev.files[ev.entry],result.edits,ev.entry);
}

test('only the observed attribute span changes even with duplicate authored IDs',()=>{
  const src='<svg><g id="dup" transform="translate(1 5)"/><g id="dup" transform="translate(1.00, 5.0) rotate(30)"/></svg>';
  const ev=svg(src,1);
  ev.node.svgParentMatrix=[0,2,-2,0,10,20];
  const params={delta:{dx:4,dy:6},parentWorldMatrix:[1,0,0,1,0,0]};
  const {edits}=transform(ev,params);
  assert.deepEqual(edits.map(e=>e.before),['translate(1.00, 5.0) rotate(30)']);
  assert.equal(edit(ev,params),src.replace('1.00, 5.0','4.00, 3.0'));
});

test('standard animated scale and parent-space pivot remain in the authored operations',()=>{
  const entry='src/scene.js';
  const src=readFileSync(join(__dirname,'../../../fixtures/standard-layer-demo',entry),'utf8');
  const session={project:{entry,workspace:{revision:1,files:{[entry]:src}}}};
  const ev=command(session,'edit.transform',{objectId:'hero-emblem'}).evidence;
  const patched=edit(ev,{delta:{dRotDeg:90,pivot:{x:0,y:0}},
    parentWorldMatrix:[2,0,0,2,0,0],worldMatrix:[2,0,0,2,10,0]});
  assert.equal(patched,src.replace('translate(960 420) scale(${pulse})','translate(955 425) scale(${pulse}) rotate(90)'));
});

test('dynamic coordinates are evaluated exactly once and a shared function is never patched globally',async()=>{
  const src='function draw(t){return `<g transform="translate(${t} 0)"/>`} '+
    'export function frameSVG(t){let n=0;return `<svg>${draw(t)}${draw(++n+t)}${n}</svg>`}';
  const patched=edit(await script(src,1),{delta:{dx:8,dy:6},parentWorldMatrix:[2,0,0,3,17,50]});
  assert.ok(patched.includes(src.slice(0,src.indexOf('export'))));
  assert.equal(await render(patched,3),'<svg><g transform="translate(3 0)"/><g transform="matrix(1 0 0 1 4 2) translate(4 0)"/>1</svg>');
  const literal='export function frameSVG(t){let n=0;return `<svg><g transform="translate(${++n+t} 0)"/>${n}</svg>`}';
  const moved=edit(await script(literal),{delta:{dy:5}});
  assert.equal(await render(moved,4),'<svg><g transform="translate(0 5) translate(5 0)"/>1</svg>');
});

test('non-commuting SVG operations use the projected matrix instead of rotating inside a nonuniform scale',()=>{
  const ev=svg('<svg><g transform="scale(2 3)"/></svg>');
  const src=edit(ev,{delta:{dRotDeg:90,pivot:{x:12,y:26}},parentWorldMatrix:[2,0,0,3,10,20]});
  assert.equal(src,'<svg><g transform="matrix(0 1 -1 0 3 1) scale(2 3)"/></svg>');
});

test('the winning inline CSS transform retains CSS units, origin, priority and unrelated paint',()=>{
  const src='<svg><g transform="scale(9)" style="transform:translate(5px, 2px) !important; fill:red"/></svg>';
  const ev=svg(src);
  ev.node.computedStyles={'transform-origin':'10px 20px','transform-box':'view-box'};
  const patched=edit(ev,{delta:{dRotDeg:90}});
  assert.equal(patched,src.replace('translate(5px, 2px)','matrix(0, 1, -1, 0, -30, -10) translate(5px, 2px)'));
});

test('planner and capability checks agree on stale, singular, driven and unresolved transform ranges',()=>{
  const ev=svg('<svg><g transform="translate(2 3)"/></svg>');
  const cases=[
    {...ev,binding:null},
    {...ev,binding:{...ev.binding,end:ev.binding.end-1}},
    {...ev,node:{...ev.node,svgParentMatrix:[0,0,0,1,0,0]}},
    {...ev,driven:new Set(['transform'])},
    {...ev,node:{...ev.node,matchedStyles:{transform:'important'}}},
    svg('<svg><g style="transform:var(--movement)"/></svg>')
  ];
  for (const item of cases) {
    assert.equal(transform(item,{delta:{dx:1}}).ok,false);
    const caps=capabilities(item,{propertyKey:'transform'},null,false);
    assert.equal(caps.runtime,true);
    assert.equal(caps.modify,false);
    assert.equal(caps.additiveTransform,false);
  }
  assert.equal(capabilities(ev,{propertyKey:'transform'},null,false).modify,true);
});
