'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const lib=require('../asset-library.cjs');
const {applyRanges}=require('../source-translator.cjs');
const {discover}=require('../placement-source.cjs');
const {buildChecks}=require('../validation-plan.cjs');
require('../layer-ops.cjs').setTemplateParser(require('../runtime/node_modules/acorn'));

const entry='scene.js', assetPath='assets/sky.js';
const scene='export function frameSVG(sec){return `<svg><rect id="base"/></svg>`}';
const stars='export function sky(time,count){ const size=2+Math.cos(time);return Array.from({length: count},(_,i)=>`<circle cx="${8*i}" cy="30" r="${size}"/>`).join("") }';
const make=()=>({entry,files:{[entry]:scene,[assetPath]:stars},existingAssets:[],pending:new Map(),
  assetPath,layerId:'evening',start:2,end:5,offset:0.25,rate:2,definition:'sky',args:[3]});
function plan(c) {
  const text=c.files[entry], start=text.indexOf(c.parentId?'<g id="props"':'<svg');
  const sourceHint={file:entry,start,end:text.indexOf('>',start)+1,kind:'tag',...c.sourceHint};
  return lib.planPlace({...c,sourceHint});
}
function placed(c) {
  const result=plan(c);
  assert.equal(result.ok,true,result.reason);
  return {...c,files:{...c.files,...result.sources,[entry]:applyRanges(c.files[entry],result.edits,entry)}};
}
async function run(c,times) {
  const code=c.files[entry].replaceAll('./'+assetPath,'data:text/javascript,'+encodeURIComponent(stars));
  const {frameSVG}=await import('data:text/javascript,'+encodeURIComponent(code));
  return times.map(t=>frameSVG(t));
}
test('ESM generator, placement and members stay distinct, two clocks share one import',async()=>{
  const a=placed(make()), b=placed({...a,layerId:'dawn',start:3,end:6,args:[5]});
  assert.equal(b.files[assetPath],stars);
  assert.equal((b.files[entry].match(/import /g)??[]).length,1);
  const output=await run(b,[6,5,3,2,1.9999]);
  assert.deepEqual(output.map(x=>(x.match(/<circle/g)??[]).length),[0,5,8,3,0]);
  assert.ok(output[2].includes(String(2+Math.cos(0.25)))&&output[2].includes(String(2+Math.cos(2.25))));
  const items=discover(b.files,b.entry);
  assert.deepEqual(items.map(p=>[p.projection.label,p.projection.start,p.clock.rate,p.clock.offset,p.reason]),
    [['evening',2,2,.25,undefined],['dawn',3,2,.25,undefined]]);
  const defs=lib.catalog(b).items.filter(item=>item.definition==='sky');
  assert.equal(defs.length,1);
  assert.deepEqual(defs[0].parameters,['count']);
  assert.deepEqual(defs[0].uses.map(site=>site.layerId),['evening','dawn']);
});
test('configuration decodes JS literals without normalizing untouched arguments or the other call',()=>{
  const c=make();
  c.files[assetPath]=stars.replace('time,count','time,count,tone,offset').replace('cy="30"','fill="${tone}" cy="${offset}"');
  const first=placed({...c,args:[3,'gold',-4]});
  const both=placed({...first,layerId:'dawn',start:5,end:7,args:[5,'pink',2]});
  const original=both.files[entry].replace('3, "gold", -4', "0x03, /* original */ 'gold', -4.0");
  assert.match(original,/0x03/);
  both.files={...both.files,[entry]:original};
  const def=lib.catalog(both).items.find(i=>i.definition==='sky');
  assert.deepEqual(def.uses.map(u=>u.args),[[3,'gold',-4],[5,'pink',2]]);
  const configure=args=>lib.planArguments({...both,args,frame:{byId:new Map()},
    evidence:{node:{origin:{placementIndex:0},domId:'evening',tag:'g',elementPath:[0]}}});
  const plan=configure([3,'blue',-4]);
  assert.equal(plan.ok,true,plan.reason);
  assert.equal(plan.edits.length,1);
  assert.equal(applyRanges(original,plan.edits,entry),original.replace("'gold'",'"blue"'));
  const count=configure([4,...def.uses[0].args.slice(1)]);
  assert.equal(count.edits.length,1);
  assert.equal(applyRanges(original,count.edits,entry),original.replace('0x03','4'));
  assert.equal(configure([3,'gold',-4]).ok,false);
  both.files={...both.files,[entry]:original.replace('-4.0','- /* axis */ (4.0)')};
  const offset=configure([3,'gold',2]);
  assert.equal(offset.ok,true,offset.reason);
  assert.equal(applyRanges(both.files[entry],offset.edits,entry),original.replace('-4.0',' /* axis */ (2)'));
  both.files={...both.files,[entry]:original.replace('0x03','2+1')};
  const computed=lib.catalog(both).items.find(i=>i.definition==='sky');
  assert.equal(computed.uses[0].args,undefined);
  assert.equal(configure([4,'gold',-4]).ok,false);
});
test('generator selection cannot execute author probes, introduce side effects, forge a scope or shadow an import',()=>{
  const c=make();
  for (const code of ['throw Error("seen");'+stars,stars.replace('2+','Math.random()+'),
      stars.replace('return Array','const side=console.log(time);return Array')]) {
    const bad={...c,files:{...c.files,[assetPath]:code}};
    assert.equal(plan(bad).ok,false);
    assert.ok(!lib.catalog(bad).items.some(row=>row.definition));
  }
  assert.ok(!plan({...c,sourceHint:{window:{start:3,end:5}}}).ok);
  assert.ok(!plan({...c,layerId:'base'}).ok);
  assert.ok(!plan({...c,definition:'unknown'}).ok);
  assert.ok(!plan({...c,args:['</g><script>']}).ok);
  assert.ok(!plan({...c,args:[]}).ok);
  const copy=placed({...c,files:{...c.files,[entry]:'const sky=1;'+scene}});
  assert.ok(!copy.files[entry].includes('${sky(('));
});
test('timed image is inserted inside the target, references identify uses and missing files, validation includes both sides',async()=>{
  const file='assets/a b.png',pending=new Map([[file,Buffer.from('pixels')]]);
  const c={...make(),pending,existingAssets:[file],assetPath:file,parentId:'props',
    files:{[entry]:scene.replace('/></svg>','/><g id="props"></g><image href="./missing.png"/></svg>')}};
  const placedImage=placed(c);
  const svg=await run(placedImage,[1,2,5]);
  assert.equal(svg[0],svg[2]);
  assert.match(svg[1],/<g id="props"><image id="evening"[^>]*href="\.\/assets\/a%20b.png"/);
  const {items}=lib.catalog(placedImage);
  assert.equal(items.find(item=>item.path==='missing.png').missing,true);
  assert.equal(items.find(item=>item.path===file).uses[0].layerId,'evening');
  const proposed=plan(c);
  const check=buildChecks({method:'asset.place',command:c,frame:{time:0,byId:new Map()},result:{layerId:'evening',...proposed.response},base:{files:c.files}});
  assert.ok(check.checks[0].time>=2 && check.checks[0].time<5);
  assert.deepEqual(check.window,{start:2,end:5});
  assert.ok(check.compareAt.some(t=>t<2&&t>1.98)&&check.compareAt.includes(2)&&check.compareAt.includes(5));
});

test('controlled preview only runs the isolated definition and verified dependency closure',async()=>{
  const c=make();
  c.files[entry]='console.log("do not run");'+scene;
  const preview=lib.preview(c);
  assert.ok(preview.entry!==entry);
  assert.equal(preview.files[entry],undefined);
  assert.match(preview.files[preview.entry],/sparks|sky\(/);
  assert.equal((await run({...c,files:{[entry]:preview.files[preview.entry]}},[0]))[0].match(/<circle/g).length,3);
  c.files={...c.files,[assetPath]:'throw Error("no");'+stars};
  assert.throws(()=>lib.preview(c),/组件|预览/);
});
test('time fragments and component links survive single-file discovery, cross-project move and missing-file reporting',()=>{
  const {references}=require('../runtime/engine/discovery.cjs');
  const js='export function frameSVG(t){return `<svg><foreignObject><video src="./assets/clip.mp4#t=${t}"></video><iframe src="./assets/view.html"></iframe></foreignObject></svg>`}';
  const items=['assets/clip.mp4','assets/view.html'];
  assert.deepEqual(references(entry,js,'index.html'),items);
  const c={...make(),files:{[entry]:js}};
  assert.deepEqual(lib.catalog(c).items.filter(i=>i.missing).map(i=>i.path),items);
  const texture='assets/t.png', external=stars.replace('<circle','<image href="./assets/t.png" x="2"/><circle');
  const source={...make(),files:{[assetPath]:external},pending:new Map([[texture,Buffer.from('bytes')]])};
  const payload=lib.portable(source);
  const placed=lib.materialize({...make(),files:{[entry]:scene},assetPath:undefined,bundle:payload});
  assert.equal(placed.assets.length,1);
  assert.match(placed.sources[placed.assetPath],/href="\.\/assets\/t-[a-f0-9]+\.png"/);
});

test('a sandboxed srcdoc stylesheet is discovered and relocated at the actual link only',()=>{
  const file='assets/a b.css', style='body{background:orange}';
  const c={...make(),files:{[entry]:scene,[file]:style},assetPath:file};
  const a=placed(c), b=placed({...a,layerId:'dawn',start:3,end:6});
  const text=b.files[entry];
  const {references}=require('../runtime/engine/discovery.cjs');
  assert.deepEqual([...new Set(references(entry,text,'index.html'))],[file]);
  const uses=lib.catalog(b).items.find(i=>i.path===file).uses;
  assert.deepEqual(uses.map(s=>[s.layerId,s.time,text.slice(s.start,s.end)]),
    [['evening',2,'./assets/a%20b.css'],['dawn',3,'./assets/a%20b.css']]);
  const literal=scene.replace('</svg>', '<foreignObject><iframe sandbox="" srcdoc="<link href=\'a.css\' rel=\'stylesheet\'><p>a.css</p>"></iframe></foreignObject></svg>');
  assert.deepEqual(lib.dependencySites(entry,literal).map(s=>s.start),[literal.indexOf('a.css')]);
  for (const html of [
    '&lt;link href="./theme.css" rel="stylesheet"&gt;',
    '🌊&#x1F30A;&copy;&#60;link rel="stylesheet" href=&quot;./theme.css&quot;&gt;'
  ]) {
    const code="export const frameSVG=()=>`<svg><foreignObject><iframe sandbox srcdoc='<p>./theme.css</p>"+
      html+"<p>./theme.css</p>'></iframe></foreignObject></svg>`";
    const original={...c,assetPath:entry,files:{[entry]:code,'theme.css':style}};
    const transfer=lib.portable(original);
    const imported=lib.materialize({...make(),assetPath:undefined,files:{[entry]:scene},bundle:transfer});
    const file=Object.keys(imported.sources).find(p=>p.endsWith('.css'));
    assert.equal(imported.sources[file],style);
    assert.equal(imported.sources[imported.assetPath],code.replace(html,html.replace('./theme.css','./'+file)));
    assert.deepEqual(references(entry,code,'index.html'),['theme.css']);
  }
  const stray='<!--'+text.slice(text.indexOf('<iframe'),text.indexOf('</iframe>')+9)+'-->';
  const portable=lib.portable({...b,assetPath:entry,files:{...b.files,[entry]:'const note=`'+stray+'`;'+text}});
  const copy=lib.materialize({...make(),files:{[entry]:scene},assetPath:undefined,bundle:portable});
  const sheet=Object.keys(copy.sources).find(p=>p.endsWith('.css'));
  assert.equal(copy.sources[sheet],style);
  assert.ok(copy.sources[copy.assetPath].includes(stray));
  assert.equal(copy.sources[copy.assetPath].split('./'+sheet).length,3);
});

test('media projection follows the consumed affine URL fragment and author gain, not file order or unattached constants',()=>{
  const audio='assets/t.wav',video='assets/test.mp4';
  const ctx={...make(),files:{[entry]:'const unused=`<audio src="./assets/a.wav"></audio>`;'+scene},
    assetPath:audio,existingAssets:[audio,video],volume:.4,rate:.5,pending:new Map([[audio,Buffer.from('a')],[video,Buffer.from('b')]])};
  const low=placed(ctx),both=placed({...low,assetPath:video,layerId:'sky',start:3,end:4,volume:0});
  const {mediaPlacements}=require('../placement-source.cjs');
  assert.deepEqual(mediaPlacements(both.files,entry),[
    {file:audio,kind:'audio',start:2,end:5,offset:.25,rate:.5,volume:.4},
    {file:video,kind:'video',start:3,end:4,offset:.25,rate:.5,volume:0}
  ]);
  assert.deepEqual(mediaPlacements({[entry]:low.files[entry].replace('this.volume=0.4','this.volume=window.gain')},entry),[]);
  assert.deepEqual(mediaPlacements({[entry]:low.files[entry].replace('assets/t.wav#t=','../private.wav#t=')},entry),[]);
  assert.deepEqual(mediaPlacements({[entry]:low.files[entry].replaceAll('src=','muted src=')},entry).map(p=>p.volume),[0]);
});

test('an asset placement must fit the verified document, even with no selected range',()=>{
  const context={...make(),frame:{duration:4}};
  assert.equal(plan(context).ok,false);
  assert.equal(plan({...context,end:4}).ok,true);
  assert.equal(plan({...context,frame:{duration:NaN}}).ok,false);
});


test('clock assignment can be declined, a scalar first argument remains a scalar',async()=>{
  const c=make();
  c.files[assetPath]='export function sky(radius){ return `<circle r="${radius}"/>` }';
  const project=placed({...c,bindTime:false});
  const instance=project.files[entry];
  assert.ok(instance.includes('sky(3)'));
  assert.equal(discover(project.files,entry)[0].clock.kind,'static');
  const def=lib.catalog(project).items.find(i=>i.definition==='sky');
  assert.equal(def.firstParameter,'radius');
  assert.deepEqual(def.uses[0].args,[3]);
  for (const first of [true,false,'3','false',-2]) {
    const next=placed({...c,bindTime:false,args:[first]});
    assert.deepEqual(lib.catalog(next).items.find(i=>i.definition==='sky').uses[0].args,[first]);
  }
  assert.equal(plan({...c,bindTime:false,rate:1,args:[]}).ok,false);
  assert.equal(plan({...c,bindTime:'no',args:[]}).ok,false);
});

test('discovery and migration follow concrete CSS import and url tokens, never displayed text',()=>{
  const {references}=require('../runtime/engine/discovery.cjs');
  const css=`/* @import "draft.css"; */
@import url("real.css") screen; @IMPORT 'visible.css';
.preview:after {content: 'url(draft.css)'; background:linear-gradient(red,blue),url("stars.svg#day")}
.card { background:url( paper.png ); color: red /* url(spare.png) */; }`;
  for (const [file,text] of [['main.css',css],['art.svg','<svg><style>'+css+'</style></svg>']]) {
    const expected=['real.css','visible.css','stars.svg','paper.png'];
    const sites=lib.dependencySites(file,text,file,true);
    assert.deepEqual(sites.map(s=>s.name),expected);
    assert.deepEqual(sites.map(s=>text.slice(s.start,s.end)),['real.css','visible.css','stars.svg#day','paper.png']);
    assert.deepEqual(references(file,text),expected);
  }
});
test('a reused glTF buffer keeps its actual path when outside the assets directory',()=>{
  const name='textures/mesh UV.bin', bytes=Buffer.from([1,2,3,4]);
  const model={asset:{version:'2.0'},scenes:[{}],buffers:[{uri:'coords.bin',byteLength:4}]};
  const bundle={entry:'mesh.gltf',files:{'mesh.gltf':Buffer.from(JSON.stringify(model)).toString('base64'),
    'coords.bin':bytes.toString('base64')}};
  const c={...make(),assetPath:undefined,bundle,existingAssets:[name],pending:new Map([[name,bytes]])};
  const result=lib.materialize(c);
  assert.equal(result.assets.length,1);
  const uri=JSON.parse(result.assets[0][1].toString('utf8')).buffers[0].uri;
  assert.equal(uri,'../textures/mesh%20UV.bin');
  const saved={...c,assetPath:result.assetPath,bundle:undefined,pending:new Map([...c.pending,...result.assets])};
  assert.equal(lib.portable(saved).files[name],bytes.toString('base64'));
});

test('a media fragment must reach the returned SVG as an actual HTML media element',()=>{
  const {mediaPlacements}=require('../placement-source.cjs');
  const player='`<foreignObject><audio src="./voice.wav#t=${t-1}"></audio></foreignObject>`';
  for (const [before,after,count] of [['<!--','-->',0],['<desc><!--','--></desc>',0],
      ['<foreignObject><template>','</template></foreignObject>',0],['<g>','</g>',1]]) {
    const frame=`export function frameSVG(t) {
      const sound=t>=1 && t<3 ? ${player} : '';
      return '<svg>${before}'+sound+'${after}</svg>';
    }`;
    for (const code of [frame,frame.replace("'+sound+'","'+(t>=1 && t<3 ? "+player+" : '')+'")]) {
      assert.equal(mediaPlacements({[entry]:code},entry).length,count,code);
    }
  }
});

test('an inert comment in a returned SVG cannot authorize reading another file',()=>{
  const code=`export function frameSVG(t){return '<svg><!--<image href="draft.png"/>--><image href="proof.png"/></svg>'}`;
  assert.deepEqual(lib.dependencySites('scene.js',code).map(x=>x.name),['proof.png']);
});
