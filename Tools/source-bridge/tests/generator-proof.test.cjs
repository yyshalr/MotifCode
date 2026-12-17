'use strict';

const {test}=require('node:test');
const assert=require('node:assert/strict');
const {parseScript}=require('../runtime/engine/source-scope.cjs');
const {buildSourceGraph}=require('../runtime/engine/source-graph.cjs');

function graph(files) {
  const scripts=Object.entries(files).map(([file,text])=>({
    file,text,base:0,ast:parseScript(file,text,true),scene:true
  }));
  return buildSourceGraph(scripts,()=>({})).sourceGraph;
}

test('ordinary functions and non-array methods cannot claim a generator or an instance by name',()=>{
  const source=graph({'entry.js':`
    const single=fn=>fn(), repeat=single, seq=single, petals=single, stars=single, letters=single;
    const custom={map:single,from:single};
    const actor=id=>id, character=opts=>opts.id, player=actor, performer=actor, gradient=actor;
    export function display() {
      return repeat(()=>'<g id="one"/>')+seq(()=>'<g id="two"/>')+petals(()=>1)+stars(()=>1)+letters(()=>1)
        +custom.map(()=>'<g id="three"/>')+custom.from(()=>1)
        +character({id:'ghost'})+actor('first')+player('second')+performer('third')+gradient('paint');
    }
  `});
  assert.deepEqual(source.dynamicGenerators,{});
  assert.deepEqual(source.sharedCallsites,{});
  assert.deepEqual(Object.keys(source.objectSemantics).sort(),['one','three','two']);
  assert.deepEqual(source.patternDefinitions,{});
});

test('a re-exported iterator identifies the actual repeated argument and its originating source range',()=>{
  const files={
    'lib.js':`export function collect(count,once,make) {
      const items=Array.from({length:count},(_,i)=>make(i));
      return items.join('')+once();
    }`,
    'barrel.js':"export {collect as paint} from './lib.js'",
    'entry.js':`import * as shapes from './barrel.js';
      const forward=(a,b)=>shapes.paint(5,b,a);
      function draw(){
        return forward(()=>'<circle id="many"/>',()=>'<rect id="single"/>');
      }
      export const scenes={intro:()=>draw()};
    `
  };
  const source=graph(files);
  assert.equal(source.objectSemantics.many.callsite.inLoop,true);
  assert.equal(source.objectSemantics.single.callsite.inLoop,false);
  const spans=source.dynamicGenerators.intro.map(g=>files[g.file].slice(g.start,g.end));
  assert.ok(spans.includes("Array.from({length:count},(_,i)=>make(i))"));
  assert.ok(spans.some(span=>span.startsWith('forward(')));
  assert.equal(new Set(spans).size,spans.length);
  assert.deepEqual(Object.values(source.sharedCallsites).map(c=>c.ids),[['many']]);
});

test('loop bodies, array callbacks and their callees are distinct from one-time arguments',()=>{
  const source=graph({
    'helper.js':`export function walk(list,paint,prepare) {
      for (const item of prepare(list)) paint(item);
    }
    export function extras() {
      const out=[];
      for (let i=0;i<5;i++) out.push('<path/>');
      return out.join('');
    }
    export function unused() { while (false) {} }`,
    'entry.js':`import {walk,extras} from './helper.js';
      const paint=()=>'<g id="named"/>';
      export function scene(){
        walk([],paint,()=>'<g id="once"/>');
        return [0,1].flatMap(i=>'<circle id="native"/>').join('')+extras();
      }
      export const scenes={start:scene};
    `
  });
  assert.equal(source.objectSemantics.once.callsite.inLoop,false);
  assert.equal(source.objectSemantics.named.callsite.inLoop,true);
  assert.equal(source.objectSemantics.native.callsite.inLoop,true);
  assert.deepEqual(source.dynamicGenerators.start.filter(g=>g.kind==='loop').map(g=>g.name).sort(),['for','for…of']);
});

test('instance IDs and gradient IDs follow the returned markup through argument and property forwarding',()=>{
  const source=graph({
    'lib.js':'export function make({key: label}) { return `<g id="${label}"><rect/></g>`; }\n'+
      'export const colors=(width,name)=>`<linearGradient id="${name}" x2="${width}"/>`;',
    'entry.js':`import {make,colors} from './lib.js';
      function build(unrelated,token){return make({key:token})}
      export function scene(){return build('ignore','real')+colors('10','fade')}
    `
  });
  assert.deepEqual(Object.keys(source.objectSemantics),['real']);
  assert.equal(source.objectSemantics.real.callsite.file,'entry.js');
  assert.equal(source.objectSemantics.real.definition.file,'lib.js');
  assert.deepEqual(Object.keys(source.patternDefinitions),['fade']);
});

test('one-time callbacks nested inside an iteration inherit its multiplicity, not a shadowed name',()=>{
  const source=graph({'entry.js':`
    const run=fn=>fn();
    function visit(emit,unused) {
      const paint=emit;
      [1,2].forEach(k=>run(()=>paint(k)));
      { const unused=()=>0; [1,2].map(()=>unused()); }
    }
    function noIterator(Array) {
      Array.from([1,2],()=>'<circle id="plain"/>');
    }
    export function scene(){
      visit(()=>'<path id="painted"/>',()=>'<path id="ignored"/>');
      noIterator({from:()=>null});
    }
  `});
  assert.equal(source.objectSemantics.painted.callsite.inLoop,true);
  assert.equal(source.objectSemantics.ignored.callsite.inLoop,false);
  assert.equal(source.objectSemantics.plain.callsite.inLoop,false);
});

test('an object spread can forward a key, while ambiguous returns cannot invent an instance',()=>{
  const source=graph({'entry.js':[
    'const draw=({key="x"}={})=>{const name=key; return `<g data-character="${name}"/>`;};',
    'const drawAgain=options=>draw({...options,opacity:.5});',
    'const present=(x,name)=>drawAgain({x,key:name});',
    'const conflict=(a,b)=>a ? `<g id="${a}"/>` : `<g id="${b}"/>`;',
    'const unused=name=>{const label=`<g id="${name}"/>`;return "none";};',
    'const pick=(radial,name)=>{const tag=radial?"radialGradient":"linearGradient";return `<${tag} id="${name}"/>`;};',
    'export function scene(){return present(1,"item")+conflict("a","b")+unused("token")+pick(true,"paint");}'
  ].join('\n')});
  assert.deepEqual(Object.keys(source.objectSemantics),['item']);
  assert.deepEqual(Object.keys(source.patternDefinitions),['paint']);
});

test('a scene instance can select an explicit spec field without a prescribed JS property name',()=>{
  const source=graph({'entry.js':[
    'const data=[{label:"circle-a"},{label:"circle-b"}];',
    'const draw=name=>`<circle id="${name}" r="10"/>`;',
    'export const paint=()=>data.map(item=>draw(item.label)).join("");'
  ].join('\n')});
  assert.deepEqual(Object.keys(source.objectSemantics),['circle-a','circle-b']);
  assert.ok(source.objectSemantics['circle-a'].callsite.instanceSpec);
  assert.deepEqual(source.sharedCallsites,{});
});

test('an uninvoked nested function cannot turn its outer argument into a generator',()=>{
  const source=graph({'entry.js':`
    function leaveIdle(callback) {
      const unused=()=>{for (const step of [1,2]) callback(step)};
      return '<rect/>';
    }
    export const scenes={paused:()=>leaveIdle(()=>'<circle id="idle"/>')};
  `});
  assert.equal(source.dynamicGenerators.paused,undefined);
  assert.equal(source.objectSemantics.idle.callsite.inLoop,false);
});

test('a later spread or computed key can invalidate the apparent instance field',()=>{
  const source=graph({'entry.js':[
    'const draw=options=>`<rect id="${options.name}"/>`;',
    'export function scene(extra,key){return draw({name:"masked",...extra})+',
    'draw({name:"shadowed",[key]:"x"})+draw({...extra,name:"final"});}'
  ].join('\n')});
  assert.deepEqual(Object.keys(source.objectSemantics),['final']);
});
