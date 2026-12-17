'use strict';

const {test}=require('node:test');
const assert=require('node:assert/strict');
const acorn=require('../runtime/node_modules/acorn');
const {planReorderShots}=require('../shot-ops.cjs');
const {applyRanges}=require('../source-translator.cjs');

const entry='scenes.mjs';
const shots=[
  {id:'a',label:'Blue',start:0,end:0.1,colorHex:'#112233',layerIds:['first']},
  {id:'b',label:'Red',start:0.1,end:0.3,colorHex:'#445566',layerIds:[]}
];
const table=[
  '[',
  "  { id:'a', start:0, end:0.1, label:'Blue', x:-4, flags:[true,{k:1}] },",
  "  /* separator */ { id:'b', end:/* right */0.3, start: 0.1, title:'Red' },",
  ']'
].join('\n');
const render='export function frameSVG(elapsed) {\n'+
  '  const clip=sequence.find(item=>item.start<=elapsed && elapsed<item.end);\n'+
  '  return [clip.id,elapsed-clip.start];\n}';
const scene='// 🎬\nconst sequence='+table+';\nexport {sequence as shots};\n'+render;
const plan=(source,override={})=>planReorderShots({files:{[entry]:source},entry,acorn,shots,shotIds:['b','a'],...override});
function apply(source,override) {
  const result=plan(source,override);
  assert.equal(result.ok,true,result.reason);
  return {...result,source:applyRanges(source,result.edits,entry)};
}
function reject(source,override) {
  const result=plan(source,override);
  assert.equal(result.ok,false,source);
  assert.equal(result.previewOnly,true);
  assert.ok(result.reason);
  assert.equal(result.edits,undefined);
}
const load=source=>import('data:text/javascript;base64,'+Buffer.from(source).toString('base64'));

test('ESM aliases use the running rows, preserve all separators and fields, and keep local time',async()=>{
  const before=await load(scene);
  const result=apply(scene);
  assert.equal(result.edits.length,2);
  assert.deepEqual(result.shots,[{...shots[1],start:0,end:0.2},{...shots[0],start:0.2,end:0.3}]);
  assert.equal(result.source,scene.replace(table,[
    '[',
    "  { id:'b', end:/* right */0.2, start: 0, title:'Red' },",
    "  /* separator */ { id:'a', start:0.2, end:0.3, label:'Blue', x:-4, flags:[true,{k:1}] },",
    ']'
  ].join('\n')));
  const after=await load(result.source);
  assert.deepEqual(before.frameSVG(0),['a',0]);
  assert.deepEqual(after.frameSVG(0),['b',0]);
  assert.deepEqual(after.frameSVG(.15),['b',.15]);
  assert.deepEqual(after.frameSVG(.2),['a',0]);
  assert.equal(apply(result.source,{shots:result.shots,shotIds:['a','b']}).source,scene);
  reject(result.source,{shotIds:['a','b']});
});

test('nested timeline aliases, seconds fields and findLast retain half-open boundaries',async()=>{
  const rows=table.replaceAll('start:', 'startSeconds:').replaceAll('end:', 'endSeconds:');
  for (const code of ['export const timeline={cuts:'+rows+'};','const rows='+rows+';export const timeline={cuts:rows};']) {
    const source=code+'export const frameSVG=beat=>timeline.cuts.findLast(s=>beat>=s.startSeconds)?.id;';
    const after=await load(apply(source).source);
    assert.equal(after.frameSVG(.19),'b');
    assert.equal(after.frameSVG(.2),'a');
  }
});

test('an inert exported schedule can be reordered without running a script to discover it',async()=>{
  const source='const rows='+table+'; export const cuts=rows;';
  const after=await load(apply(source).source);
  assert.deepEqual(after.cuts.map(({id,start,end})=>[id,start,end]),[['b',0,.2],['a',.2,.3]]);
});

test('requests must be exact permutations of a current, unique, continuous table',()=>{
  for (const shotIds of [['a','a'],['b','a','b'],['q','a'],['b'],['a','b'],[1,2],null]) reject(scene,{shotIds});
  for (const observed of [[],undefined,shots.slice().reverse(),[shots[0],{...shots[1],start:2}],
      [shots[0],{...shots[1],label:'Old'}]]) reject(scene,{shots:observed});
  reject(scene.replace("id:'b'","id:'a'"),{shots:[shots[0],{...shots[1],id:'a'}]});
  reject(scene.replace('start: 0.1','start: 0.15'),{shots:[shots[0],{...shots[1],start:.15}]});
  reject(scene.replace('start: 0.1','start: 0.3'),{shots:[shots[0],{...shots[1],start:.3}]});
  reject(scene.replace('start: 0.1','start: 0.1,startSeconds:2'));
});

test('no inferred table by spelling, dynamic initializer, mutation or duplicate export',()=>{
  reject(scene.replace('export {sequence as shots};','const cuts=sequence;'));
  reject(scene+'\nexport const cuts='+table+';');
  reject(scene+'\nexport const timeline={shots:sequence};');
  reject(scene.replace('x:-4','x:sideEffect()'));
  reject(scene.replace('x:-4','x:0,x:2'));
  reject(scene.replace('x:-4','...rest'));
  reject(scene.replace('x:-4','get x(){return 5}'));
  reject(scene.replace('x:-4','flags:[{x:sideEffect()}]'));
  reject(scene+'\nsequence.reverse();');
  reject(scene.replace('return [clip','clip.x++;return [clip'));
  reject(scene.replace('return [clip','clip.flags.v=1;return [clip'));
  reject(scene.replace('return [clip','return [sequence[0].id,clip'));
  reject(scene.replace('export {sequence as shots};','export {shots} from "./missing.js";'));
});

test('independent renderer, numeric gates, captured global clocks and other dispatch styles are not retimed',()=>{
  reject(scene.replace(render,'export const frameSVG=beat=>beat<.1?"a":"b"'));
  reject(scene.replace('return [clip.id,elapsed-clip.start];','return 42;'));
  reject(scene.replace('elapsed<item.end','elapsed<=item.end'));
  reject(scene.replace('elapsed<item.end','elapsed<0.1'));
  reject(scene.replace('elapsed<item.end','elapsed<item.end && item.x>0'));
  reject(scene.replace('return [clip','if(elapsed>=0 && elapsed<0.1) return "inserted"; return [clip'));
  reject(scene.replace('return [clip','__svgEditTime=elapsed;return [clip'));
  reject(scene.replace('return [clip','return [draw(elapsed),clip'));
  reject(scene.replace('return [clip','return [clip.id,elapsed,clip'));
  reject(scene.replace('return [clip','return [clip.start<0.1,clip'));
  reject(scene.replace('return [clip','return [arguments[0]<0.1,clip'));
  reject(scene.replace(render,'export function frameSVG(elapsed){const fn=()=>sequence.find(x=>x.end>elapsed).id;return 1}'));
  reject(scene.replace(render,'export function frameSVG(elapsed){return sequence.find(x=>x.end>elapsed).start===0}'));
});
