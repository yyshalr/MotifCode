'use strict';

const assert = require('node:assert/strict');
const { test } = require('node:test');
const acorn = require('../runtime/node_modules/acorn');
const layer = require('../layer-ops.cjs');
const planner = require('../operation-planner.cjs');
const {resolveBinding} = require('../source-translator.cjs');

function target(files, entry, start=files[entry].indexOf('<rect')) {
  const sourceHint={file:entry,start,end:layer.findOpeningTagEnd(files[entry],start).openEnd};
  return {files,entry,layerId:'target',binding:resolveBinding({files,entry,sourceHint,tag:'rect'})};
}
const vector = require('../vector-ops.cjs');

layer.setTemplateParser(acorn);

function patched(files, plan, file) {
  assert.equal(plan.ok, true, plan.reason);
  return plan.edits.filter(edit => edit.file === file).sort((a, b) => b.start - a.start)
    .reduce((src, edit) => src.slice(0, edit.start) + edit.after + src.slice(edit.end), files[file]);
}

async function run(source, seconds) {
  acorn.parse(source, { ecmaVersion: 'latest', sourceType: 'module' });
  const { frameSVG } = await import('data:text/javascript,' + encodeURIComponent(source));
  return frameSVG(seconds);
}

function keyframe(files, entry, options = {}) {
  return planner.planEditAnimationKeyframe({
    files, entry, acorn, payload: { layerId: 'target', propertyKey: 'opacity', time: 3, value: 0.6, ...options }
  });
}

test('compositing and vector appearance preserve procedural attribute and inline-style values', () => {
  const files = { 'scene.mjs': 'export function frameSVG(t) { return `<svg><rect id="target" opacity="${t / 2}" style="mix-blend-mode:${blend(t)}"/></svg>`; }' };
  const ev = target(files,'scene.mjs');
  const composition = planner.compositing(ev,{opacity:0.5});
  const vectorEdit = planner.appearance(ev,{opacity:0.5});
  for (const plan of [composition,vectorEdit]) {
    const result = patched(files,plan,'scene.mjs');
    assert.ok(result.includes('t / 2') && result.includes('blend(t)'));
    assert.match(result,/__svgEdit\(/);
    acorn.parse(result,{ecmaVersion:'latest',sourceType:'module'});
  }
  const blend = planner.compositing(ev,{blendMode:'multiply'});
  assert.equal(blend.ok,false);
  assert.equal(blend.previewOnly,true);
  const inline = { 'stage.svg': '<svg><rect id="target" style="opacity:var(--alpha)"/></svg>' };
  const dynamic = target(inline,'stage.svg');
  assert.equal(planner.compositing(dynamic,{opacity:0.5}).ok,false);
  assert.equal(planner.appearance(dynamic,{opacity:0.5}).ok,false);
  const literal = {'stage.svg':'<svg><rect style="fill: red; opacity: 0.2 !important"/></svg>'};
  const changed = planner.appearance(target(literal,'stage.svg'), {opacity:0.75});
  assert.equal(patched(literal,changed,'stage.svg'),'<svg><rect style="fill: red; opacity: 0.75 !important"/></svg>');
});

test('root insertion uses the actual JS quote, template, and SVG source locations', async () => {
  const entry = 'scene.mjs';
  const hostileLabel = 'text ` ${9} \\ "quote"';
  for (const expr of [
    "'<svg id=\"stage\">' + content + '</svg>'",
    '"<svg id=\\"stage\\">" + content + "</svg>"',
    '`<svg id="stage">${content}</svg>`'
  ]) {
    const source = 'export function frameSVG(t) { const content = "<g></g>"; return ' + expr + '; }';
    const files = { [entry]: source };
    const plan = vector.planCreateVectorShape({
      files, entry, layerId: 'text', tag: 'text', textContent: hostileLabel
    });
    assert.match(await run(patched(files, plan, entry), 0), /text ` \$\{9\} \\ "quote"/);
  }
});

test('an unproven root branch is declined, an exact span targets only its branch', async () => {
  const entry = 'scene.mjs';
  const source = 'export function frameSVG(t) { if (t < 1) return `<svg id="early"></svg>`; return `<svg id="late"></svg>`; }';
  const files = { [entry]: source };
  const options = { files, entry, layerId: 'added', tag: 'rect' };
  assert.equal(vector.planCreateVectorShape(options).ok, false);
  const start = source.indexOf('<svg id="early"');
  const result = patched(files, vector.planCreateVectorShape({
    ...options, sourceHint: { file: entry, start, end: source.indexOf('>', start) + 1 }
  }), entry);
  assert.match(await run(result, 0), /id="added"/);
  assert.doesNotMatch(await run(result, 2), /id="added"/);
});

test('a lexical clock never introduces an unbound t', async () => {
  const entry = 'scene.mjs';
  const source = 'export function frameSVG(seconds) { return `<svg><rect id="target"/></svg>`; }';
  const files = { [entry]: source };
  const result = patched(files, keyframe(files, entry), entry);
  assert.doesNotMatch(result,/__motifEval|motif:keyframes/);
  const next = { [entry]: result };
  const edited = patched(next, keyframe(next,entry,{time:1,value:.2}),entry);
  assert.match(await run(edited,2),/opacity="0.4"/);
  assert.match(await run(result, 3), /opacity="0.6"/);
});

test('a verified single local helper forwards frame time to its own formal argument', async () => {
  const entry = 'scene.mjs';
  const source = 'function art(clock) { return `<svg><rect id="target"/></svg>`; } export function frameSVG(seconds) { return art(seconds); }';
  const files = { [entry]: source };
  const result = patched(files, keyframe(files, entry), entry);
  assert.doesNotMatch(result,/__motifEval|motif:keyframes/);
  const next = { [entry]: result };
  const edited = patched(next, keyframe(next,entry,{time:1,value:.2}),entry);
  assert.match(await run(edited,2),/opacity="0.4"/);
  assert.match(await run(result, 3), /opacity="0.6"/);
});

test('an offset helper fails closed before injecting an entry-relative clock', () => {
  const entry = 'scene.mjs';
  const files = { [entry]: 'function art(c) { return `<svg><rect id="target"/></svg>`; } export function frameSVG(t) { return art({t:t-2}); }' };
  const plan = keyframe(files, entry);
  assert.equal(plan.ok, false);
  assert.equal(plan.previewOnly, true);
});

test('a verified static source span disambiguates duplicate IDs', () => {
  const entry = 'stage.svg';
  const source = '<svg><rect id="target" opacity="0.2"/><rect id="target" opacity="0.4"/></svg>';
  const files = { [entry]: source };
  const start = source.lastIndexOf('<rect');
  const plan = planner.compositing(target(files,entry,start),{opacity:0.5});
  assert.equal(patched(files, plan, entry), '<svg><rect id="target" opacity="0.2"/><rect id="target" opacity="0.5"/></svg>');
});

test('concatenated SVG roots bind to the live revision and never trust authored origins', () => {
  const {instrumentSnapshotFiles}=require('../runtime/poc/origin-tracer.cjs');
  const {sourceHint}=require('../source-translator.cjs');
  const entry='scene.js';
  const files={[entry]:`export function frameSVG(t){return '<svg class="'+t+'"><g data-motif-origin="0"/></svg>'}`};
  const traced=instrumentSnapshotFiles(files,'data-proof');
  assert.match(traced.files[entry],/<svg data-proof="0"/);
  const session={project:{workspace:{revision:'1',files}},originTable:traced.originTable};
  const hint=sourceHint(session,{sourceOrigin:{revision:'1',index:0}});
  const plan=layer.planCreateLayer({files,entry,layerId:'new',sourceHint:hint});
  assert.ok(plan.ok,plan.reason);
  assert.throws(()=>sourceHint(session,{sourceOrigin:{revision:'0',index:0}}),{code:'STALE_MAPPING'});
});

test('reordering after a closed group retains the enclosing SVG',()=>{
  const files={'art.svg':'<svg><g><rect/></g><path id="item"/></svg>'};
  const plan=layer.planReorderLayer({files,layerId:'item',direction:'down'});
  assert.equal(patched(files,plan,'art.svg'),'<svg><path id="item"/><g><rect/></g></svg>');
});
