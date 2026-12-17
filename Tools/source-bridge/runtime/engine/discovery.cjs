'use strict';
const fs = require('node:fs');
const path = require('node:path');
const parse5 = require('parse5');
const acorn = require('acorn');
const {resourceBase,markupReferences,cssReferences} = require('./source-scope.cjs');
const {readRecord} = require('../poc/workspace.cjs');
const {captureResources,mime,snapshotBytes} = require('../poc/resources.cjs');

const sourceExt = new Set(['.html','.htm','.css','.js','.mjs','.svg']);
const htmlExt = new Set(['.html','.htm']);
const jsExt = new Set(['.js','.mjs']);
const runnable = file => htmlExt.has(ext(file)) || jsExt.has(ext(file)) || ext(file)==='.svg';
const isMotifPath = file => typeof file==='string' && file.split(path.sep).includes('.motif');
const excluded = name => name.startsWith('.') || name === 'node_modules' || name === '__MACOSX';
const ext = file => path.extname(file).toLowerCase();
function stamp(location) {
  try {
    const st=fs.lstatSync(location,{bigint:true,throwIfNoEntry:false});
    return st ? [st.dev,st.ino,st.mode,st.size,st.ctimeNs].join('/') : null;
  } catch (error) {
    if (error.code==='ENOTDIR') return null;
    throw error;
  }
}
const fail = (code,message) => Object.assign(Error(message),{code});
function classify(file) {
  if (sourceExt.has(ext(file))) return 'source';
  return Object.hasOwn(mime,ext(file)) ? 'asset' : 'other';
}
function dependencyPath(file) {
  return typeof file==='string' && !/[\\\0]/.test(file) && file.split('/').every(s=>s && !excluded(s)) &&
    ['source','asset'].includes(classify(file));
}
function references(file,text,page=file) {
  const refs=new Set();
  function css(value) {
    try { for (const site of cssReferences(value)) refs.add(site.ref); }
    catch { /* Report malformed source separately during validation. */ }
  }
  function script(value) {
    let ast;
    try { ast=acorn.parse(value,{ecmaVersion:'latest',sourceType:'module'}); }
    catch { try { ast=acorn.parse(value,{ecmaVersion:'latest',sourceType:'script'}); } catch { return; } }
    function walk(node) {
      if (!node || typeof node!=='object') return;
      if (['ImportDeclaration','ImportExpression','ExportNamedDeclaration','ExportAllDeclaration'].includes(node.type)) {
        if (typeof node.source?.value==='string') refs.add(node.source.value);
      }
      for (const {ref} of markupReferences(node)) refs.add([/\.m?js$/i.test(page)?'index.html':page,ref]);
      const base=resourceBase(node,file,page);
      if (base && typeof node.arguments[0]?.value==='string') refs.add([base,node.arguments[0].value]);
      for (const child of Object.values(node)) walk(child);
    }
    walk(ast);
  }
  function html(node) {
    const a=Object.fromEntries((node.attrs??[]).map(x=>[x.name,x.value]));
    if (a.src) refs.add(a.src);
    if (a.poster) refs.add(a.poster);
    if (a.href && ['link','image','use'].includes(node.tagName)) refs.add(a.href);
    if (a.srcset) for (const item of a.srcset.split(',')) refs.add(item.trim().split(/\s+/)[0]);
    if (a.style) css(a.style);
    if (node.tagName==='style') css(node.childNodes.map(n=>n.value??'').join(''));
    if (node.tagName==='script' && !a.src) script(node.childNodes.map(n=>n.value??'').join(''));
    for (const child of node.childNodes??[]) html(child);
    if (node.content) html(node.content);
  }
  const type=ext(file);
  if (['.html','.htm','.svg'].includes(type)) html(parse5.parse(text));
  else if (type==='.css') css(text);
  else if (['.mjs','.js'].includes(type)) script(text);
  return [...refs].flatMap(item=>{
    const [owner,ref]=typeof item==='string' ? [file,item] : item;
    if (!ref || ref.startsWith('#') || ref.startsWith('//') || ref.includes('\\') || /^[a-z][\w+.-]*:/i.test(ref)) return [];
    try {
      const name=decodeURIComponent(ref.split(/[?#]/)[0]);
      const relative=path.posix.normalize(name.startsWith('/') ? name.slice(1) : path.posix.join(path.posix.dirname(owner),name));
      if (path.isAbsolute(relative) || relative.includes('\\') || relative.includes('\0') || relative.split('/').some(s=>!s || excluded(s))) return [];
      return [relative];
    } catch { return []; }
  });
}

function selectedRoot(selection) {
  const location=path.resolve(selection);
  const st=fs.lstatSync(location);
  if (st.isSymbolicLink()) throw fail('UNSAFE_PATH','Select the real project or HTML file');
  const selected=fs.realpathSync(location);
  if (st.isDirectory()) return {root:selected,selected};
  if (st.isFile() && runnable(selected)) return {root:path.dirname(selected),selected,single:path.basename(selected)};
  throw fail('NO_ENTRY','Expected a directory or native HTML, SVG or JavaScript file');
}

function discover({root,single,additionalAssets=[]}) {
  if (fs.realpathSync(root)!==root) throw fail('UNSAFE_PATH','Project root moved');
  const records=new Map(), assets=[], files=new Map(), ids=new Set(), nodes=new Map();
  const stamps=new Map([[root,stamp(root)]]);
  function add(file,type,st) {
    // Large scripts can be consumed by WebKit without being decoded, edited
    // or analyzed as workspace text. Capture their file identity for reads.
    if (type==='source' && (htmlExt.has(ext(file)) || jsExt.has(ext(file))) && st.size>snapshotBytes) {
      type='asset';
      nodes.set(file,{path:file,type,reason:'TOO_LARGE'});
    }
    if (st.nlink!==1) { nodes.set(file,{path:file,type:'blocked'}); return; }
    if (type==='source') {
      const limit=htmlExt.has(ext(file)) || jsExt.has(ext(file)) ? snapshotBytes : Infinity;
      try {
        const record=readRecord(root,file,limit);
        records.set(file,record);
        st=record.stat;
      }
      catch (error) {
        if (error.code==='TOO_LARGE') { nodes.set(file,{path:file,type:'other',reason:'TOO_LARGE'}); return; }
        if (error.code!=='ENCODING') throw error;
        nodes.set(file,{path:file,type:'blocked',reason:'ENCODING'});
        files.set(file,{type:'blocked',id:st.dev+':'+st.ino,hash:error.hash});
        return;
      }
    } else if (type==='asset') assets.push(file);
    else return;
    const id=st.dev+':'+st.ino;
    if (ids.has(id)) throw fail('UNSAFE_PATH','Duplicate file identity: '+file);
    ids.add(id);
    files.set(file,{id,hash:records.get(file)?.hash,type});
  }
  function visit(file) {
    if (isMotifPath(file) || nodes.has(file)) return;
    const location=path.join(root,file);
    stamps.set(location,stamp(location));
    let st;
    try { st=fs.lstatSync(location); }
    catch (e) { if (e.code==='ENOENT'||e.code==='ENOTDIR') return; throw e; }
    if (st.isSymbolicLink() || fs.realpathSync(location)!==location) {nodes.set(file,{path:file,type:'blocked'});return;}
    const type=st.isDirectory()?'directory':st.isFile()?classify(file):'blocked';
    nodes.set(file,{path:file,type});
    if (type==='directory') {
      if (!single) for (const name of fs.readdirSync(location).sort()) if (!excluded(name)) visit(path.join(file,name));
    } else if (type==='asset' || type==='source') {
      add(file,type,st);
      if (single && records.has(file)) for (const ref of references(file,records.get(file).text,single)) visit(ref);
    }
  }
  if (single) visit(single);
  else for (const name of fs.readdirSync(root).sort()) if (!excluded(name)) visit(name);
  for (const asset of additionalAssets) {
    if (!dependencyPath(asset)) throw fail('UNSAFE_PATH','Invalid dependency path');
    visit(asset);
  }
  const captured=captureResources(root,assets);
  for (const file of assets) files.get(file).hash=captured.hash(file);
  const tree=[];
  function children(dir) {
    if (dir==='.') return tree;
    if (!nodes.has(dir)) nodes.set(dir,{path:dir,type:'directory'});
    const parent=nodes.get(dir);
    return parent.children??=([]);
  }
  if (single) for (const file of [...nodes.keys()]) {
    for (let dir=path.dirname(file);dir!=='.';dir=path.dirname(dir)) children(dir);
  }
  for (const [file,node] of [...nodes].sort(([a],[b])=>a.localeCompare(b))) children(path.dirname(file)).push(node);
  const entries=[...records.keys()].filter(runnable).sort();
  return {tree,records,files,assets:captured,entries,stamps};
}
module.exports={selectedRoot,discover,stamp,references,isMotifPath,dependencyPath};
