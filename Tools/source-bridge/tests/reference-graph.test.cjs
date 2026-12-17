'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const {referenceGraph,affectedOwners,referenceIssue,deletionIssue}=require('../reference-graph.cjs');
const {planDeleteLayers,setTemplateParser}=require('../layer-ops.cjs');
setTemplateParser(require('../runtime/node_modules/acorn'));

const entry='drawing.svg';
const markup=(style,attrs='class="token"')=>'<svg xmlns="http://www.w3.org/2000/svg"><style>'+style+
  '</style><clipPath id="clip"><circle id="dot"/></clipPath><rect id="tile" '+attrs+'/></svg>';
function impact(files,file=entry,target='<circle') {
  const origin={file,start:files[file].indexOf(target)};
  return affectedOwners({hint:{origin},layerId:'dot'},referenceGraph(files,file));
}
for (const [name,css,attrs,extra] of [
  ['inherited variable',':root{--clip:url(#clip)}.token{clip-path:var(--clip)}'],
  ['variable chain',':root{--m:var(--c);--c:url(#clip)}.token{clip-path:var(--m)}'],
  ['inline use',':root{--m:url(#clip)}','style="clip-path:var(--m)"'],
  ['attribute use',':root{--m:url(#clip)}','clip-path="var(--m)"'],
  ['import cycle','@import url("./styles/a.css");',undefined,{
    'styles/a.css':'@import "b.css";','styles/b.css':'@import "a.css";.token{clip-path:url(#clip)}'}],
  ['escaped URL','.token{clip-path:url(#c\\6cip)}'],
  ['escaped selector','.to\\6b en{clip-path:url(#clip)}'],
  ['uppercase URL','.token{clip-path:URL("#clip")}']
]) test('P0-04 CSS '+name+' identifies the reference consumer and blocks deletion',()=>{
  const files={...extra,[entry]:markup(css,attrs)};
  const scope=impact(files);
  assert.deepEqual(scope?.owners.sort(),['dot','tile']);
  assert.equal(scope.unknown,false);
  const plan=planDeleteLayers({files,layerIds:['clip']});
  assert.equal(plan.ok,false);
  assert.ok(referenceIssue(files,{...files,[entry]:files[entry].replace('id="clip"','id="renamed"')},entry));
});

test('P0-04 shadowable custom properties do not authorize editing a single apparent owner',()=>{
  const files={[entry]:markup(':root{--c:url(#clip)}.token{--c:none;clip-path:var(--c)}')};
  const scope=impact(files);
  assert.equal(scope?.unknown,true);
  assert.ok(scope.owners.includes('tile'));
});

test('P0-04 an unused CSS variable is not an active consumer',()=>{
  assert.equal(impact({[entry]:markup(':root{--unused:url(#clip)}')}),undefined);
});

for (const [name,tail] of [
  ['late clone','const n=document.getElementById("dot");if(time>5)stage.append(n.cloneNode(true))'],
  ['late use','if(time>5)document.getElementById("stamp").setAttribute("href","#dot")'],
  ['late template','if(time>5)stage.innerHTML+=`<use href="#dot"/>`'],
  ['external script','']
]) test('P0-04 '+name+' in a regular HTML document cannot silently widen an edit',()=>{
  const files={'index.html':'<!doctype html><svg><circle id="dot"/><use id="stamp"/></svg>'+
    (tail?'<script>'+tail+'</script>':'<script src="more.js"></script>'),
    'more.js':'if(time>10)document.querySelector("#stamp").setAttributeNS(null,"href","#dot")'};
  const scope=impact(files,'index.html');
  assert.ok(scope && (scope.owners.length>1 || scope.unknown));
  assert.equal(planDeleteLayers({files,layerIds:['dot']}).ok,false);
});

test('P0-04 unresolved href expressions also block deleting their possible targets',()=>{
  const file='scene.mjs';
  const code='export function frameSVG(t){return `<svg><circle id="dot"/><use href="${where(t)}"/></svg>`}';
  const files={[file]:code};
  assert.equal(impact(files,file)?.unknown,true);
  assert.ok(deletionIssue(files,[{file,openStart:code.indexOf('<circle'),closeEnd:code.indexOf('<use')}],file));
});


const html='index.html';
const drawing='<svg><circle id="dot" class="red"/><circle id="blue"/><path id="other"/><use id="stamp" href="#blue"/></svg>';
for (const [name,code] of [
  ['SVGAnimatedString', 'u.href.baseVal=t>2?"#dot":"#blue"'],
  ['attribute node value', "u.getAttributeNode('href').value='#dot'"],
  ['namespaced attribute node', "const attr=u.getAttributeNodeNS(null,'href'); attr.nodeValue='#dot'"],
  ['named node map', "u.attributes.getNamedItem('href').textContent='#dot'"],
  ['named attribute property', "const attr=u.attributes.href;attr.value='#dot'"],
  ['attribute arguments spread', "const args=['href','#dot'];u.setAttribute(...args)"],
  ['namespaced array spread', "u.setAttributeNS(null,...['href','#dot'])"],
  ['assigned fields', "const ref=u.href; Object.assign(ref,{baseVal:'#dot'})"],
  ['aliased assigned fields', "const merge=Object.assign; merge(u.getAttributeNode('href'), {value:'#dot'})"],
  ['reflect setter', "Reflect.set(u.href,'baseVal','#dot')"],
  ['bound property', 'const h=u.href;h.baseVal="#dot"'],
  ['bound setter', 'const set=u.setAttribute.bind(u);set("href",t?"#dot":"#blue")'],
  ['call forwarding', 'Element.prototype.setAttribute.call(u,"href","#dot")'],
  ['apply forwarding', 'u.setAttributeNS.apply(u,[null,"href","#dot"])'],
  ['partial bind', 'const write=u.setAttribute.bind(u,"href");write("#d"+"ot")'],
  ['named value', 'const id="dot"; u.setAttribute("href","#"+id)'],
  ['an attribute query', 'document.querySelector("circle[class=red]").cloneNode(true)'],
  ['a type query', 'const a=document.querySelector("circle:first-of-type");a.cloneNode(true)'],
  ['a composed selector', 'document.querySelector("svg > .red").cloneNode(true)'],
  ['a partial template', 'stage.innerHTML+=`<use href="#d` + `ot"/>`'],
  ['an aliased concatenation', 'const id="dot";stage.innerHTML+=\'<use href="#\' + id + \'"/>\'']
]) test('P0-04 delayed '+name+' cannot edit or delete a later consumer source',()=>{
  const source=drawing+'<script>const u=document.getElementById("stamp");if(t>9){'+code+'}</script>';
  const files={[html]:source};
  const graph=referenceGraph(files,html);
  assert.ok(impact(files,html),'missed '+code);
  const start=source.indexOf('<circle');
  assert.ok(deletionIssue(files,[{file:html,openStart:start,closeEnd:source.indexOf('/>',start)+2}],html));
  const other=source.indexOf('<path');
  assert.equal(affectedOwners({layerId:'other',hint:{origin:{file:html,start:other}}},graph),undefined,'unrelated path');
});

test('P0-04 clone evidence for anonymous markup protects only matching source sites',()=>{
  const files={[html]:'<svg><rect x="1"/><rect x="8"/><path/></svg><script>document.querySelector(`rect[x="8"]`).cloneNode(true)</script>'};
  assert.equal(impact(files,html,'<rect x="1"'),undefined);
  assert.ok(impact(files,html,'<rect x="8"'));
});

test('P0-04 split literal keeps UTF-16 anchors and complete use chains',()=>{
  const file='art.mjs';
  const source='export const frameSVG=t=>`<svg><circle id="dot"/>`+(t>8?\'<use id="late" href="#d\'+"ot"+\'"/>\':"")+"</svg>"';
  const scope=impact({[file]:source},file);
  assert.deepEqual(scope?.owners,['dot','late']);
  assert.equal(scope.edges[0].start,source.indexOf('<use'));
});

const measuredCopy=(extra='',cleanup='return surface.removeChild(probe),host.removeChild(surface),box')=>
  'function measure(shape){var box,surface=makeSurface(),probe=shape.cloneNode(true);'+
  'probe.style.display="block";surface.appendChild(probe);host.appendChild(surface);'+
  'try{box=probe.getBBox()}catch(e){}'+extra+cleanup+'}';
for (const [name,script,privateCopy] of [
  ['temporary measurement',measuredCopy(),true],
  ['expression list',measuredCopy().replace(';surface.appendChild(probe);',',surface.appendChild(probe),'),true],
  ['without removal',measuredCopy('','return box'),false],
  ['captured by a callback',measuredCopy('later(()=>host.appendChild(probe));'),false],
  ['conditionally removed',measuredCopy('','if(done)surface.removeChild(probe);return box'),false],
  ['early return',measuredCopy('if(ready)return box;'),false],
  ['second owner',measuredCopy('saved=probe;'),false],
  ['exposed through the container',measuredCopy('saved=surface.firstChild;'),false],
  ['escaping through an observer',measuredCopy('capture(surface);'),false],
  ['retained on an exception',measuredCopy('try{measureOther()}catch(e){return e}'),false],
  ['container detached with contents',measuredCopy('','return host.removeChild(surface),box'),false],
  ['mount result escapes',measuredCopy().replace('surface.appendChild','saved=surface.appendChild'),false],
  ['different parent',measuredCopy().replace('surface.removeChild','host.removeChild'),false],
  ['async measurement',measuredCopy('await frame();').replace('function','async function'),false],
  ['another permanent clone',measuredCopy()+';function build(shape){host.appendChild(shape.cloneNode(true))}',false]
]) test('P0-04 the clone graph distinguishes '+name,()=>{
  const html='index.html';
  const graph=impact({[html]:'<svg><circle id="dot"/></svg><script src="helpers.js"></script>','helpers.js':script},html);
  assert.equal(!graph?.unknown,privateCopy);
});

for (const [name,code,markup,expected] of [
  ['plain shape','', '', false],
  ['existing use','', '<use/>',true],
  ['inactive use','if(later) stage.innerHTML += "<use/>";','',true],
  ['created use','const instance=document.createElementNS(ns,"use");','',true],
  ['unknown node type','const instance=document.createElementNS(ns,tag());','',true],
  ['dynamic markup','stage.innerHTML=render();','',true],
  ['closed factory','(function(){function make(k){return doc.createElementNS(ns,k)}make("svg");make("div")})()','',false],
  ['closed factory with a use','(function(){function make(k){return doc.createElementNS(ns,k)}make("use")})()','',true],
  ['escaping factory','(function(){function make(k){return doc.createElementNS(ns,k)}lib.make=make})()','',true],
  ['explicit href','function route(el,v){el.setAttribute("href",v)}','',true]
]) test('P0-04 a generic attribute sink and '+name,()=>{
  const html='index.html';
  const doc='<svg><circle id="dot"/>'+markup+'</svg><script src="lib.js"></script><script>'+code+'</script>';
  const scope=impact({[html]:doc,'lib.js':'function set(el,name,v){return el.setAttribute(name,v)}'},html);
  assert.equal(!!scope?.unknown,expected);
});
