'use strict';

const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const os = require('node:os');
const vm = require('node:vm');
const {exportHtmlReview} = require('../runtime/engine/export-html.cjs');

async function review(t, snapshot, bundle=false) {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(),'review-'));
  t.after(() => fs.rm(dir,{recursive:true,force:true}));
  const outputPath = path.join(dir,bundle ? 'bundle' : 'review.html');
  const config = {outputPath,packageMode:bundle ? 'bundle-dir' : 'single-file'};
  await exportHtmlReview({snapshot,config});
  return fs.readFile(bundle ? path.join(outputPath,'index.html') : outputPath,'utf8');
}

test('review re-samples replacement nodes after the authored seek and skips non-time animations', async t => {
  const html = await review(t,{entry:'page.html',files:{'page.html':'<svg></svg>'}});
  const adapter = html.match(/<script id="animation-source">([\s\S]*?)<\/script>/)[1];
  const samples = [];
  let svg, effect;
  const scrolling = {timeline:{},pause(){assert.fail('unexpected scroll seek')}};
  const doc = {
    timeline:{},fonts:{ready:Promise.resolve()},getElementById(){},
    querySelectorAll: tag => tag==='svg' ? [svg] : [],
    getAnimations: () => [effect,scrolling]
  };
  const win = {document:doc, async __seek(seconds) {
    await Promise.resolve();
    svg = {setCurrentTime(time){this.time=time},pauseAnimations(){this.paused=true}};
    effect = {timeline:doc.timeline,pause(){this.paused=true}};
    samples.push({seconds,svg,effect});
  }};
  const frame = {style:{},contentWindow:win,addEventListener(_,load){this.load=load}};
  const stage = {append(child){child.load()}};
  const document = {getElementById:()=>stage,createElement:()=>frame};
  const window = {};
  vm.runInNewContext(adapter,{window,document,ResizeObserver:class {observe(){}}});
  const draw = (await window.reviewAnimation).mount();
  await draw(1.5);
  await draw(0.25);
  assert.deepEqual(samples.map(({seconds,svg,effect})=>[seconds,svg.time,svg.paused,effect.currentTime,effect.paused]),
    [[1.5,1.5,true,1500,true],[0.25,0.25,true,250,true]]);
});

test('module artwork uses the harness root and only referenced resources are bundled', async t => {
  const snapshot = {
    entry:'src/start.mjs',
    files:{
      'src/start.mjs':"export {frameSVG} from './draw.js'",
      'src/draw.js':'const icon="./img/a.png"; export function frameSVG(clock){return `<svg><image href="${icon}" x="${clock}"/></svg>`}'
    },
    resources:{'img/a.png':Buffer.from('artwork'),'src/img/a.png':Buffer.from('wrong')}
  };
  const html = await review(t,snapshot);
  assert.match(html,/shalr-review:src\/draw.js/);
  assert.ok(html.includes('data:image/png;base64,'+Buffer.from('artwork').toString('base64')));
  assert.ok(!html.includes(Buffer.from('wrong').toString('base64')));
  assert.ok((await review(t,snapshot,true)).includes('./assets/img/a.png'));
});

test('review uses the author clock without overwriting local, paused, or scaled effects',async t=>{
  const html=await review(t,{entry:'page.html',files:{'page.html':'<svg></svg>'}});
  const adapter=html.match(/<script id="animation-source">([\s\S]*?)<\/script>/)[1];
  const svg={time:0,getCurrentTime(){return this.time},animationsPaused(){return this.paused},
    pauseAnimations(){this.paused=true},setCurrentTime(t){this.time=t}};
  const effect=(playState,playbackRate=1,currentTime=0)=>({playState,playbackRate,currentTime,pause(){this.playState='paused'}});
  const controlled=effect('running'), passive=effect('paused',1,430), slow=effect('running',.25);
  const doc={fonts:{ready:Promise.resolve()},getElementById(){},querySelectorAll:tag=>tag==='svg'?[svg]:[],
    getAnimations:()=>[controlled,passive,slow]};
  const win={document:doc,animationReview:{async seekTime(time) {
      await Promise.resolve();
      controlled.currentTime=time*200;
      svg.setCurrentTime(time/3);
    }},__seek(){assert.fail('secondary clock was invoked')},gsap:{version:'3.1',globalTimeline:{
      getChildren:()=>assert.fail('no library seek when the project owns time')
    }}};
  const frame={style:{},contentWindow:win,addEventListener(_,load){this.load=load}};
  const stage={append(child){child.load()}};
  const document={getElementById:()=>stage,createElement:()=>frame};
  const window={};
  vm.runInNewContext(adapter,{window,document,ResizeObserver:class {observe(){}}});
  const draw=(await window.reviewAnimation).mount();
  for (const seconds of [0,1.5,.75,.75,0,1.5]) {
    await draw(seconds);
    assert.deepEqual([svg.time,controlled.currentTime,passive.currentTime,slow.currentTime],
      [seconds/3,seconds*200,430,seconds*250]);
  }
});

test('author seeks to the same zero time are not confused with untouched native clocks',async t=>{
  const html=await review(t,{entry:'page.html',files:{'page.html':'<svg></svg>'}});
  const adapter=html.match(/<script id="animation-source">([\s\S]*?)<\/script>/)[1];
  class SVGRoot {
    constructor(){this.time=0;this.paused=true}
    getCurrentTime(){return this.time}
    animationsPaused(){return this.paused}
    pauseAnimations(){this.paused=true}
    unpauseAnimations(){this.paused=false}
    setCurrentTime(time){this.time=time}
  }
  class Animation {
    constructor(){this.playState='running'; this.value=0; this.playbackRate=1}
    get currentTime(){return this.value}
    set currentTime(value){this.value=value}
    pause(){this.playState='paused'}
  }
  const still=new SVGRoot(), normal=new SVGRoot(), held=new Animation(), active=new Animation();
  const doc={fonts:{ready:Promise.resolve()},getElementById(){},querySelectorAll:tag=>tag==='svg'?[still,normal]:[],
    getAnimations:()=>[held,active]};
  const win={document:doc,SVGSVGElement:SVGRoot,Animation,__seek(){still.setCurrentTime(0);held.currentTime=0}};
  const frame={style:{},contentWindow:win,addEventListener(_,load){this.load=load}};
  const document={getElementById:()=>({append(child){child.load()}}),createElement:()=>frame};
  const window={};
  vm.runInNewContext(adapter,{window,document,ResizeObserver:class {observe(){}}});
  const draw=(await window.reviewAnimation).mount();
  for (const t of [0,.5,1.2,0,.5]) {
    await draw(t);
    assert.deepEqual([still.time,normal.time,held.currentTime,active.currentTime],[0,t,0,t*1000]);
  }
});

test('a WebKit visibility cycle may resume the held SVG, but explicit author clocks still win',async()=>{
  const clock=vm.runInNewContext(await fs.readFile(path.join(__dirname,'../runtime/engine/scene-clock.js'),'utf8')+
    '\ncreateSceneClock');
  class Root {
    time=0; paused=false; seeks=0;
    getCurrentTime(){return this.time}
    animationsPaused(){return this.paused}
    pauseAnimations(){this.paused=true}
    unpauseAnimations(){this.paused=false}
    setCurrentTime(t){this.time=t;this.seeks++}
  }
  const native=new Root(), scripted=new Root(), released=new Root(), local=new Root();
  let renders=0;
  const win={SVGSVGElement:Root, document:{querySelectorAll:()=>[native,scripted,released,local]},
    __seek(t){renders++;local.setCurrentTime(t/4)}};
  const drive=clock(win);
  await drive(4);
  assert.deepEqual([native.time,scripted.time,released.time,local.time],[4,4,4,1]);
  // A window suspension changes the native state without calling any JS setter.
  native.paused=false;
  native.time=5.25;
  scripted.setCurrentTime(7);
  released.unpauseAnimations();
  released.time=6;
  drive.restoreSVG();
  assert.deepEqual([native.time,native.paused,scripted.time,released.time,released.paused,local.time],
    [4,true,7,6,false,1]);
  drive.restoreSVG();
  assert.equal(native.seeks,2);
  assert.equal(renders,1);
  native.time=4.3;
  await drive(2);
  assert.deepEqual([native.time,scripted.time,local.time,renders],[2,7,.5,2]);
});

test('explicit replacement cannot remove a project or a nonempty review folder',async t=>{
  const root=await fs.mkdtemp(path.join(os.tmpdir(),'review-output-'));
  t.after(()=>fs.rm(root,{force:true,recursive:true}));
  const project=path.join(root,'project'), other=path.join(root,'other');
  const page='<p>Author source</p>', entry=path.join(project,'index.html');
  await fs.mkdir(project);
  await fs.mkdir(other);
  await fs.writeFile(entry,page);
  await fs.writeFile(path.join(other,'sentinel'),'keep');
  await fs.symlink(project,path.join(root,'alias'));
  const snapshot={root:project,entry:'index.html',files:{'index.html':page}};
  for (const outputPath of [entry,path.join(root,'alias','index.html'),project,other]) {
    const packageMode=outputPath.endsWith('html')?'single-file':'bundle-dir';
    await assert.rejects(exportHtmlReview({snapshot,config:{outputPath,packageMode,overwrite:true}}),
      error=>['INVALID_OUTPUT','OUTPUT_EXISTS'].includes(error.code));
    assert.equal(await fs.readFile(entry,'utf8'),page);
    assert.equal(await fs.readFile(path.join(other,'sentinel'),'utf8'),'keep');
  }
  const target=path.join(root,'old.html');
  await fs.writeFile(target,'previous');
  await exportHtmlReview({snapshot,config:{outputPath:target,overwrite:true}});
  assert.match(await fs.readFile(target,'utf8'),/Author source/);
});

test('the offline fetch table contains only referenced files, relative to the document',async t=>{
  const source='<script src="./js/main.js"></script>';
  const requested=Buffer.from('{"color":"lime"}'), unrelated=Buffer.from('do not publish this file');
  const snapshot={entry:'html/index.html',files:{'html/index.html':source,
    'html/js/main.js':"fetch('data.json?ts='+performance.now()); window.fetch('../log.txt'); fetch('missing.json')"},
    resources:{'html/data.json':requested,'html/js/data.json':unrelated,'private.json':unrelated,'log.txt':Buffer.from('news')}};
  const html=await review(t,snapshot);
  assert.ok(html.includes(requested.toString('base64')));
  assert.ok(html.includes(Buffer.from('news').toString('base64')));
  assert.ok(!html.includes(unrelated.toString('base64')));
  const outputPath=path.join(await fs.mkdtemp(path.join(os.tmpdir(),'review-fetch-')),'bundle');
  t.after(()=>fs.rm(path.dirname(outputPath),{force:true,recursive:true}));
  const report=await exportHtmlReview({snapshot,config:{outputPath,packageMode:'bundle-dir'}});
  assert.ok(report.warnings.some(w=>w.includes('missing.json')));
  assert.deepEqual(await fs.readFile(path.join(outputPath,'assets/html/data.json')),requested);
  assert.deepEqual((await fs.readdir(path.join(outputPath,'assets'))).sort(),['html','log.txt']);
});

test('a set of workspace resources also protects pending output names',async t=>{
  const root=await fs.mkdtemp(path.join(os.tmpdir(),'review-set-'));
  t.after(()=>fs.rm(root,{recursive:true,force:true}));
  const snapshot={root,entry:'index.html',files:{'index.html':'<svg></svg>'},resourcePaths:new Set(['new.png'])};
  await assert.rejects(exportHtmlReview({snapshot,config:{outputPath:path.join(root,'new.png')}}),{code:'INVALID_OUTPUT'});
  await exportHtmlReview({snapshot,config:{outputPath:path.join(root,'review.html')}});
});

test('the module entry observes explicit native time writes before importing the renderer',async t=>{
  const doc=await review(t,{entry:'scene.js',files:{'scene.js':'export function frameSVG(){return "<svg/>"}'}});
  const source=doc.match(/window\.reviewAnimation = reviewDocument\((.*)\);/)[1];
  const [,page]=JSON.parse('['+source+']');
  assert.ok(page.includes('observeSceneClocks(window)'));
  assert.ok(page.indexOf('observeSceneClocks(window)')<page.indexOf('window.__motifReviewModules=import('));
});

test('computed fetch packages observed snapshot data and omits unrelated or unregistered paths',async t=>{
  const requested=Buffer.from('{"color":"purple"}'), privateData=Buffer.from('not-requested');
  const snapshot={entry:'index.html',files:{'index.html':"<script>fetch(['da','ta'].join('')+'.json')</script>"},
    resources:{'data.json':requested,'private.json':privateData},requestedData:['data.json','../data.json','never.json']};
  const html=await review(t,snapshot);
  assert.ok(html.includes(requested.toString('base64')));
  assert.ok(!html.includes(privateData.toString('base64')));
  assert.ok(!html.includes('never.json'));
});

test('computed imports map only modules observed inside the source snapshot',async t=>{
  const snapshot={entry:'index.html',files:{'index.html':"<script>async function pick(key){ return import('./'+key+'.js') }</script>",
    'one.js':"export {data} from './child.mjs'",'child.mjs':"export const data='known-observation'",
    'other.js':"export const unrelated='do-not-package-this'"},
    requestedModules:['one.js','unavailable.js','../outside.mjs']};
  const html=await review(t,snapshot);
  assert.match(html,/known-observation/);
  assert.doesNotMatch(html,/do-not-package-this/);
});

test('placed HTML and CSS use isolated embedded documents with rebased images in offline review',async t=>{
  const page='<!doctype html><link rel="stylesheet" href="./paint.css"><body><img src="./badge.png"><b>Title</b>';
  const css='body{color:#6e1283;background:url(./badge.png)}';
  const snapshot={entry:'scene.js',files:{
    'scene.js':'export function frameSVG(t){return `<svg><foreignObject><iframe sandbox="" src="./assets/title.html"></iframe></foreignObject></svg>`}',
    'assets/title.html':page, 'assets/paint.css':css,'assets/hidden.html':'no-bundling-hidden'},
    resources:{'assets/badge.png':Buffer.from('pixel-proof'),'assets/unused.jpg':Buffer.from('unused')}};
  const html=await review(t,snapshot);
  assert.ok(html.includes('6e1283') && html.includes('cGl4ZWwtcHJvb2Y='),'missing component CSS or binary');
  assert.ok(!html.includes('no-bundling-hidden') && !html.includes(Buffer.from('unused').toString('base64')));
});

test('offline Three only packages proven loads and their relative buffers and images',async t=>{
  const files={'index.html':'<script type="module" src="./scene.js"></script>','scene.js':`
      import * as T from './three.module.js';
      import {GLTFLoader} from './GLTFLoader.js';
      const renderer=new T.WebGLRenderer();
      const stage=new T.Scene(),cam=new T.PerspectiveCamera();
      const model=await new GLTFLoader().loadAsync('./models/lamp.gltf');
      const tile=await new T.TextureLoader().loadAsync('./print.png');
      const decoy=other.loadAsync('./unrelated.png');
      renderer.render(stage,cam);`,
    'three.module.js':'export const version=1;', 'GLTFLoader.js':'export class GLTFLoader {}'};
  const model={asset:{version:'2.0'},scenes:[{}],buffers:[{uri:'./mesh.bin'}],images:[{uri:'./map.png'}]};
  const raw=Buffer.from(JSON.stringify(model));
  const resources={'models/lamp.gltf':raw,'models/mesh.bin':Buffer.from('model bytes'),
    'models/map.png':Buffer.from('mapped image'),'print.png':Buffer.from('texture bytes'),
    'unrelated.png':Buffer.from('decoy not selected')};
  for (const bundle of [false,true]) {
    const html=await review(t,{entry:'index.html',files,resources},bundle);
    for (const name of ['models/mesh.bin','models/map.png','print.png']) {
      assert.ok(html.includes(resources[name].toString('base64')),name);
    }
    assert.equal(html.includes(resources['unrelated.png'].toString('base64')),false);
    assert.ok(!html.includes('motif.scene.three'));
    assert.equal(raw.toString(),JSON.stringify(model));
  }
});

test('an offline stylesheet preserves displayed URL text and never embeds commented dependencies',async t=>{
  const page='<link rel="stylesheet" href="./paint.css"><div style="background:url(real.png)"></div>';
  const css=`/* @import "note.css"; */
@import url("./ink.css") screen;
.title::after{content:'url(draft.png)'} .coat{background:url("real.png")}`;
  const snapshot={entry:'index.html',files:{'index.html':page,'paint.css':css,
    'ink.css':'div{color:#3782aa}','note.css':'body{line-height:777px}'},
    resources:{'real.png':Buffer.from('needed'),'draft.png':Buffer.from('unrelated')}};
  const html=await review(t,snapshot);
  assert.ok(html.includes('#3782aa') && html.includes('@media screen') && html.includes('url(draft.png)'));
  assert.ok(html.includes('bmVlZGVk') && !html.includes('dW5yZWxhdGVk') && !html.includes('777px'));
});

test('a commented out SVG or JS example is not artwork in the offline package',async t=>{
  const html=await review(t,{entry:'frame.js',files:{
    'frame.js':`// const tip = '<iframe sandbox src="unrelated.html"></iframe><image href="./draft.png"/>';
export function frameSVG(t){return '<svg><!-- <image href="old.png"/> --><image href="keep.png"/></svg>'}`,
    'unrelated.html':'<body>UNREFERENCED-DOCUMENT</body>'},
    resources:{'old.png':Buffer.from('old-artwork'),'draft.png':Buffer.from('draft-artwork'),'keep.png':Buffer.from('visible-artwork')}});
  assert.ok(html.includes(Buffer.from('visible-artwork').toString('base64')));
  for (const label of ['old-artwork','draft-artwork']) assert.ok(!html.includes(Buffer.from(label).toString('base64')),label);
  assert.ok(!html.includes('UNREFERENCED-DOCUMENT'));
});

test('video markup keeps a static file when its time fragment is authored as an expression', async t=>{
  const html=await review(t,{entry:'frame.js',files:{
    'frame.js':'export function frameSVG(t){return `<svg><foreignObject><video src="sample.mp4#t=${t*2}"></video></foreignObject></svg>`}'},
    resources:{'sample.mp4':Buffer.from('a real dependency')}});
  assert.ok(html.includes('data:video/mp4;base64,'+Buffer.from('a real dependency').toString('base64')));
});

test('CSS import layer and supports qualifiers keep their distinct conditions',async t=>{
  const css='@import url("./ink.css") layer(artwork) supports(display:grid) screen;\n'+
    '@import "./halo.css" layer supports(selector(:has(*)));';
  const html=await review(t,{entry:'index.html',files:{
    'index.html':'<style>'+css+'</style>',
    'ink.css':'body{color:#8373ab}', 'halo.css':'.halo{opacity:.527}'}});
  assert.ok(html.includes('@layer artwork') && html.includes('@supports (display:grid)') && html.includes('@media screen'));
  assert.ok(html.includes('@supports (selector(:has(*)))') && !html.includes('@media layer'));
  assert.ok(html.includes('#8373ab') && html.includes('.527'));
});

test('a suspended auto-preload retries only the same unmodified local movie before seeking', async () => {
  const clock = vm.runInNewContext(await fs.readFile(path.join(__dirname,'../runtime/engine/scene-clock.js'),'utf8')+
    '\ncreateSceneClock');
  for (const state of ['suspended','zero','removed','retimed','replaced','rebound','playing']) {
    const target=state==='zero'?0:.65, timers=new Map(), commands=[];
    let src='data:video/mp4;base64,AA==#t='+target, seek=0, loads=0, renders=0;
    const node=Object.assign(new EventTarget(),{
      localName:'video', parentElement:{localName:'div',childElementCount:1,
        parentElement:{localName:'foreignObject',childElementCount:1}},
      isConnected:true, preload:'auto', paused:true, pause(){}, duration:2,
      hasAttribute(key){return key==='playsinline'}, getAttribute(key){if (key==='src') return src},
      load(){
        this.readyState=1;this.networkState=1;
        if (++loads===2) {
          this.readyState=2;
          this.dispatchEvent(new Event('loadeddata'));
        }
      }
    });
    Object.defineProperty(node,'currentTime',{
      get(){return seek},
      set(value){
        commands.push(value);
        seek=value;
        if (this.readyState===1) this.seeking=true;
        else this.dispatchEvent(new Event('seeked'));
      }
    });
    const win={location:{protocol:'file:'},document:{querySelectorAll:q=>q==='svg'?[]:[node]},atob,Blob,
      setTimeout(fn,ms){timers.set(fn,ms);return fn},clearTimeout(fn){timers.delete(fn)}};
    const work=clock(win)(.9,async()=>{renders++});
    await new Promise(setImmediate);
    assert.deepEqual(commands,[],'allow the decoder to deliver its initial picture');
    if (state==='removed') node.isConnected=false;
    if (state==='retimed') seek=1;
    if (state==='replaced') node.srcObject=new Blob(['other']);
    if (state==='rebound') src='data:video/mp4;base64,AA==#t=1';
    if (state==='playing') node.paused=false;
    for (const [timer] of [...timers].sort((a,b)=>a[1]-b[1])) if (timers.delete(timer)) timer();
    const recover=state==='suspended' || state==='zero';
    if (recover) await work;
    else await assert.rejects(work,/加载超时/);
    assert.deepEqual(commands,recover && target?[target]:[],state);
    assert.equal(loads,recover?2:1);
    assert.equal(renders,1);
    assert.equal(timers.size,0);
  }
});

test('a local video seek stalled at metadata can recover without replaying the author or loading a new source', async () => {
  const clock = vm.runInNewContext(await fs.readFile(path.join(__dirname,'../runtime/engine/scene-clock.js'),'utf8')+
    '\ncreateSceneClock');
  for (const state of ['firstFrame','recover','stuck','removed','rebound','replaced','retimed','error','throws']) {
    let loads = 0, renders = 0, seek = 0, src = 'data:video/mp4;base64,AA==#t=0.3';
    const timers = new Map(), commands = [];
    const node = Object.assign(new EventTarget(), {
      localName:'video', parentElement:{localName:'div',childElementCount:1,
        parentElement:{localName:'foreignObject',childElementCount:1}},
      readyState:0, isConnected:true, preload:state==='firstFrame'?'auto':'metadata', duration:2, paused:true, pause(){},
      hasAttribute(key){return key==='playsinline'}, getAttribute(key){if (key==='src') return src},
      load(){loads++;this.readyState=1}
    });
    Object.defineProperty(node,'currentTime',{
      get(){return seek},
      set(value) {
        commands.push(value);
        if (state==='throws' && commands.length===2) throw Error('seek interrupted');
        seek=value;
        this.seeking=true;
        if ((commands.length === 2 && state === 'recover') || (state==='firstFrame' && this.readyState>=2)) {
          this.seeking=false;
          this.readyState=2;
          this.dispatchEvent(new Event('seeked'));
        }
      }
    });
    const win = {location:{protocol:'file:'},document:{querySelectorAll:q=>q==='svg'?[]:[node]},atob,Blob,
      setTimeout(fn,ms){timers.set(fn,ms);return fn},clearTimeout(fn){timers.delete(fn)}};
    const work = clock(win)(0.9,async()=>{renders++});
    await new Promise(setImmediate);
    if (state==='firstFrame') {
      assert.deepEqual(commands,[], 'a seek at loadedmetadata can suspend WebKit before its first frame');
      node.readyState=2;
      node.dispatchEvent(new Event('loadeddata'));
      await new Promise(setImmediate);
    }
    if (state==='retimed') seek=0.65;
    if (state==='removed') node.isConnected=false;
    if (state==='rebound') src='data:video/mp4;base64,AA==#t=1.5';
    if (state==='replaced') node.srcObject=new Blob(['other']);
    if (state==='error') {node.error={code:3};node.dispatchEvent(new Event('error'))}
    for (const [timer] of [...timers].sort((a,b)=>a[1]-b[1])) if (timers.delete(timer)) timer();
    if (state==='recover'||state==='firstFrame') await work;
    else await assert.rejects(work,state==='error'?/解码失败/:state==='throws'?/定位失败/:/加载超时/);
    assert.equal(loads,1);
    assert.equal(renders,1);
    assert.deepEqual(commands,['recover','stuck','throws'].includes(state)?[.3,.3]:[.3],state);
    assert.equal(timers.size,0);
  }
});
