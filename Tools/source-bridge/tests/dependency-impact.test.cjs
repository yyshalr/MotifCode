'use strict';
const {test} = require('node:test');
const assert = require('node:assert/strict');
const {CompilerGraph} = require('../runtime/engine/compiler-graph.cjs');

test('transaction dependency graph invalidates only dependent consumers in overlapping intervals', () => {
  const shared = {file:'shared.js',symbol:'sharedFigure',start:0,end:23};
  const graph = new CompilerGraph().rebuild({
    entry:'entry.js', files:{'entry.js':'','shared.js':'','a.js':'','b.js':'','c.js':''},
    instances:[
      {id:'A',file:'a.js',definitions:[shared],intervals:[{start:0,end:3}]},
      {id:'B',file:'b.js',definitions:[shared],intervals:[{start:2,end:8}]},
      {id:'C',file:'c.js'}
    ]
  });
  assert.deepEqual([...graph.fileInstances.get('shared.js')],['A','B']);
  assert.deepEqual([...graph.fileInstances.get('c.js')],['C']);
  assert.deepEqual(graph.impactOfFiles(['shared.js']).intervals,[{start:0,end:3},{start:2,end:8}]);
  const local = graph.impactOfFiles(['a.js','a.js']);
  assert.deepEqual(local.affectedInstances,['A']);
  assert.deepEqual(local.unaffectedInstances,['B','C']);
  assert.equal(local.fullInvalidation,false);
  assert.deepEqual(graph.impactOfFiles(['sharedFigure']).affectedInstances,['A','B']);
  assert.deepEqual(graph.impactOfFiles(['shared.js','b.js']).unaffectedInstances,['C']);
  assert.deepEqual(graph.impactOfFiles([]).unaffectedInstances,['A','B','C']);
  for (const file of ['entry.js','new.js']) {
    const impact = graph.impactOfFiles([file]);
    assert.equal(impact.fullInvalidation,true);
    assert.deepEqual(impact.affectedInstances,['A','B','C']);
    assert.deepEqual(impact.unaffectedInstances,[]);
  }
});
