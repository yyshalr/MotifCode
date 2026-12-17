'use strict';

const assert = require('node:assert/strict');
const {test} = require('node:test');
const {planCreateLayer} = require('../layer-ops.cjs');

function plan(params, source = '<svg><g id="parent"></g></svg>') {
  return planCreateLayer({entry:'art.svg', files:{'art.svg':source}, layerId:'created', ...params});
}

function attrs(result) {
  assert.ok(result.ok, result.reason);
  return Object.fromEntries([...result.edits[0].after.matchAll(/([\w-]+)="([^"]*)"/g)].map(([,k,v]) => [k,v]));
}

const box = {x:-90,y:23,w:32,h:17};
for (const tag of ['rect','circle']) {
  test(tag + ' fits the live viewport after parent projection', () => {
    for (const matrix of [null, [0,2,-3,0,38,100], [-2,1,0.2,1,-20,4]]) {
      const parent = matrix ? {parentId:'parent',parentWorldMatrix:matrix} : {};
      const p = attrs(plan({tag,...parent,viewBox:box}));
      const [a,b,c,d,e,f] = matrix ?? [1,0,0,1,0,0];
      const cx = tag === 'rect' ? +p.x + p.width/2 : +p.cx;
      const cy = tag === 'rect' ? +p.y + p.height/2 : +p.cy;
      const rx = tag === 'rect' ? p.width/2 : +p.r;
      const ry = tag === 'rect' ? p.height/2 : +p.r;
      assert.ok(rx > 0 && ry > 0);
      assert.ok(Math.abs(a*cx + c*cy + e - box.x - box.w/2) < 1e-9);
      assert.ok(Math.abs(b*cx + d*cy + f - box.y - box.h/2) < 1e-9);
      assert.ok(Math.abs(a)*rx + Math.abs(c)*ry < box.w/2);
      assert.ok(Math.abs(b)*rx + Math.abs(d)*ry < box.h/2);
    }
  });
}

test('invalid parent or viewport produces no edit', () => {
  for (const parentWorldMatrix of [undefined, [1,2,2,4,3,4], [1,0,0,1,0,Infinity], [1,0]]) {
    const result = plan({parentId:'parent',viewBox:box,parentWorldMatrix});
    assert.equal(result.ok, false);
    assert.equal(result.edits, undefined);
  }
  assert.equal(plan({viewBox:{...box,w:0}}).ok, false);
});

test('explicit attributes take precedence, group has no shape defaults', () => {
  const attributes = {width:'5',y:'0',fill:'none',opacity:'0'};
  const p = attrs(plan({viewBox:box,attributes}));
  for (const [k,v] of Object.entries(attributes)) assert.equal(p[k],v);
  assert.deepEqual(attrs(plan({tag:'g',viewBox:box})), {id:'created'});
});

test('source-only creation uses literal bounds or relative units', () => {
  const p = attrs(plan({tag:'circle'}, '<svg viewBox="5,10,20,20"></svg>'));
  assert.equal(+p.cx, 15);
  assert.equal(+p.cy, 20);
  assert.match(attrs(plan({})).width, /%$/);
});
