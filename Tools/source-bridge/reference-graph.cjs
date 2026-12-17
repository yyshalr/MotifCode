'use strict';

const postcss=require('./runtime/node_modules/postcss');
const parse5=require('./runtime/node_modules/parse5');
const {parseMarkup,embedded}=require('./runtime/engine/source-syntax.cjs');
const {localReference}=require('./runtime/engine/source-scope.cjs');
const {sourceIndex}=require('./runtime/engine/source-graph.cjs');
const {scriptConsumers,possibleMatch}=require('./script-consumers.cjs');

// A source position identifies a declaration within a snapshot. A fragment
// identifier, including one in imported CSS, belongs to a document.
const location=(file,start)=>JSON.stringify([file,start]);
const reference=(file,id)=>JSON.stringify([file,id]);
const idReferences=/^aria-(?:labelledby|describedby|controls|owns|flowto|activedescendant|details|errormessage)$/;
const urlReferences=/^(?:style|fill|stroke|filter|mask|clip-path|cursor|marker(?:-start|-mid|-end)?)$/;
const svgNS='http://www.w3.org/2000/svg';
function append(index,key,value) {
  if (!index.has(key)) index.set(key,[]);
  index.get(key).push(value);
}

function links(name,value) {
  if (typeof value!=='string' || !value) return [];
  if (name==='href' || name==='xlink:href') return [value.trim()];
  if (idReferences.test(name)) return value.trim().split(/\s+/).map(id=>'#'+id);
  if (name==='begin'||name==='end') return [...value.matchAll(/(?:^|;)\s*([^;\s]+)(?=\.[a-zA-Z])/g)].map(m=>'#'+m[1]);
  if (!urlReferences.test(name)) return [];
  return [...decodeCSS(value).matchAll(/url\(\s*(["']?)([^()"']*?)\1\s*\)/gi)].map(m=>m[2].trim());
}

// CSS escapes apply to identifiers as well as to url() arguments.
function decodeCSS(text) {
  return text.replace(/\\(?:([a-f\d]{1,6})(?:\r\n|[\t\n\f\r ])?|(\r\n|.))/gis,(_,hex,other)=>{
    if (!hex) return /[\r\n\f]/.test(other) ? '' : other;
    const n=parseInt(hex,16);
    return n && n<=0x10ffff && !(n>=0xd800 && n<=0xdfff) ? String.fromCodePoint(n) : '\ufffd';
  });
}

// Collect definitions first. A variable can be consumed in another stylesheet,
// in an inline declaration or in a presentation attribute. If several cascades
// could supply its value, keep every possible edge and flag the ambiguity.
function cssReferences(files,nodes,sheets,edge,issues) {
  const definitions=new Map(),uses=[],imports=new Set();
  const hasVar=text=>/var\s*\(/i.test(text);
  function record(node,base,name,value,selectors) {
    name=decodeCSS(name);
    if (name.startsWith('--')) {
      append(definitions,reference(node.document,name),{base,value});
    } else if (urlReferences.test(name.toLowerCase()) && (hasVar(value) || /url\s*\(|\\/i.test(value))) {
      uses.push({node,base,name:name.toLowerCase(),value,selectors});
    }
  }
  for (const node of nodes) for (const [key,value] of Object.entries(node.attrs)) {
    if (key==='style' && /var\s*\(|--|\\/i.test(value)) sheets.push({node,base:node.document,css:'*{'+value+'}',inline:true});
    else if (key!=='style' && hasVar(value)) record(node,node.document,key,value);
  }
  for (const {node,css,base,inline} of sheets) {
    try {
      const root=postcss.parse(css);
      root.walkAtRules(/^import$/i,rule=>{
        const match=/^(?:url\(\s*)?(?:["']([^"']+)["']|([^\s)'";]+))/i.exec(rule.params);
        const file=match && localReference(base,decodeCSS(match[1]??match[2]));
        const key=reference(node.document,file);
        if (!file || imports.has(key) || typeof files[file]!=='string') return;
        imports.add(key);
        sheets.push({node,base:file,css:files[file]});
      });
      root.walkDecls(decl=>record(node,base,decl.prop,decl.value,inline?undefined:decl.parent.selectors??[]));
    } catch { issues.add(node.document); }
  }
  for (const {node,base,name,value,selectors} of uses) {
    const targets=[];
    if (!selectors) targets.push([node,false]);
    else if (!selectors.length) targets.push([node,true]);
    else for (const raw of selectors) {
      const selector=decodeCSS(raw);
      if (selectorMatches(node,selector)===undefined) targets.push([node,true]);
      else for (const item of nodes) {
        if (item.document===node.document && selectorMatches(item,selector)) targets.push([item,false]);
      }
    }
    const pending=[{base,value,unknown:false}],seen=new Set();
    while (pending.length) {
      const item=pending.pop();
      for (const [owner,unknown] of targets) edge(owner,name,item.value,unknown || item.unknown,item.base);
      for (const match of decodeCSS(item.value).matchAll(/var\(\s*(--[^\s,)]+)/gi)) {
        if (seen.has(match[1])) continue;
        seen.add(match[1]);
        const options=definitions.get(reference(node.document,match[1]))??[];
        for (const choice of options) pending.push({...choice,unknown:item.unknown || options.length>1});
      }
    }
  }
}

function dynamicReference(node,id,pending) {
  return pending.file===node.document && id.startsWith(pending.parts[0]) && id.endsWith(pending.parts.at(-1)) &&
    (pending.name==='href' || pending.name==='xlink:href' ||
      /^(lineargradient|radialgradient|filter|mask|pattern|clippath|marker)$/i.test(node.tag));
}

function selectorMatches(node,selector) {
  if (!/^(?:\*|[\w-]+)?(?:[.#][\w-]+)*$/.test(selector)) return undefined;
  const tag=selector.match(/^[\w-]+/)?.[0];
  return (!tag || node.tag===tag) && [...selector.matchAll(/([.#])([\w-]+)/g)].every(([,prefix,key])=>
    prefix==='#' ? node.attrs.id===key : node.attrs.class?.split(/\s+/).includes(key));
}

function referenceGraph(files,entry,frame) {
  const sites=new Map(), ids=new Map(), incoming=new Map(), outgoing=new Map(), sheets=[];
  const nodes=[], live=new Map(), issues=new Set(), index=new Map(), dynamic=[];
  const scripts=[],entryScripts=[],writes=[],linked=new Set(),referenceHosts=new Set();
  const canReference=tag=>/^(?:use|image|feImage|linearGradient|radialGradient|pattern|filter|textPath|mpath|animate\w*|set|discard|a|tref)$/i.test(tag);
  function includeModule(document,file) {
    const id=location(document,file);
    if (linked.has(id) || !file || typeof files[file]!=='string') return;
    linked.add(id);
    scripts.push({document,file,source:files[file],start:0});
  }
  if (/\.m?js$/i.test(entry)) includeModule(entry,entry);
  const svgDocument=n=>n.namespaceURI===svgNS || /\.svg$/i.test(n.file);
  function edge(owner,name,value,uncertain=false,base=owner.document) {
    for (const raw of links(name,value)) {
      const split=raw.indexOf('#');
      if (split<0 || split===raw.length-1) {
        if (raw.includes('\u0001')) dynamic.push({owner,name,file:owner.document,parts:['','']});
        continue;
      }
      const file=split===0 ? owner.document : localReference(base,raw);
      if (!file || !Object.hasOwn(files,file)) continue;
      let id;
      try { id=decodeURIComponent(raw.slice(split+1)); } catch { continue; }
      if (id.includes('\u0001')) {
        // Match the proved literal prefix and suffix only. A dynamic paint
        // server cannot reference a shape, but a dynamic <use> can.
        dynamic.push({owner,name,file,parts:id.split(/\u0001+/)});
        continue;
      }
      if (/\s/.test(id) || id.includes('${')) continue;
      const key=reference(file,id);
      const identity=JSON.stringify([owner.file,owner.start,name,key]);
      if (index.has(identity)) {
        if (uncertain) index.get(identity).uncertain=true;
        continue;
      }
      const link={owner,name,key,id,file,uncertain};
      index.set(identity,link);
      append(incoming,key,link);
      append(outgoing,owner,link);
    }
  }
  function add({file,document=file,start,end,tag,attrs,namespaceURI,parent}) {
    const node={file,document,start,end,tag,attrs,namespaceURI,parent};
    if (canReference(tag)) referenceHosts.add(document);
    sites.set(location(file,start),node);
    if (attrs.id && !/[\s\u0001]/.test(attrs.id)) append(ids,reference(document,attrs.id),node);
    for (const [name,value] of Object.entries(attrs)) {
      if (name==='href' && !svgDocument(node)) continue;
      edge(node,name,value);
    }
    nodes.push(node);
    return node;
  }
  function read(root,file,source,document=file,offset=0,fragment=false,address=pos=>pos+offset) {
    const pending=[{n:root}];
    while (pending.length) {
      const {n,parent}=pending.pop();
      const loc=n.sourceCodeLocation;
      let current=parent;
      if (n.tagName && loc?.startTag && (!fragment || loc.startOffset>0) && loc.startOffset+offset>=0) {
        const attrs=Object.fromEntries(n.attrs.map(a=>[a.prefix?a.prefix+':'+a.name:a.name,a.value]));
        current=add({file,document,start:address(loc.startOffset),end:address(loc.endOffset),
          tag:n.tagName,attrs,namespaceURI:n.namespaceURI,parent});
        if (!fragment && n.tagName==='script' && (!attrs.type || /^(?:module|(?:text|application)\/(?:java|ecma)script)$/i.test(attrs.type))) {
          if (attrs.src || attrs.href) includeModule(document,localReference(document,attrs.src??attrs.href));
          else {
            const {start,text}=embedded(n,source);
            scripts.push({file,document,start,source:text});
          }
        }
        if (n.tagName==='style') sheets.push({node:current,css:embedded(n,source).text,base:document});
        if (n.tagName==='link' && attrs.rel?.toLowerCase().split(/\s+/).includes('stylesheet')) {
          const base=localReference(document,attrs.href);
          if (base && typeof files[base]==='string') sheets.push({node:current,css:files[base],base});
        }
      }
      for (const child of n.childNodes??[]) pending.push({n:child,parent:current});
    }
  }
  for (const [file,source] of Object.entries(files)) {
    if (!/\.(?:svg|html?)$/i.test(file)) continue;
    try { read(parseMarkup(file,source,()=>{}),file,source); }
    catch { issues.add(file); }
  }
  // Include potentially inactive consumers. An inline script uses document
  // offsets, while a module may be linked from several separate documents.
  for (const {file,document,source,start} of scripts) {
    if (!/(?:href|<|createElement|innerHTML|outerHTML|insertAdjacentHTML|parseFromString|cloneNode|getAttributeNode|\.attributes\b|setAttribute|classList|className|\.style|url\s*\(|\bid\s*=|\bimport\b|\bexport\b|\b(?:frameSVG|__seek|seekTime|seek)\b)/i.test(source)) continue;
    const graph=sourceIndex(start?{...files,[file]:source}:files);
    const mod=graph.moduleFor(file);
    if (!mod) { issues.add(document); continue; }
    if (document===entry) entryScripts.push({graph,mod});
    scriptConsumers({mod,graph,file,document,start,includeModule,record:write=>writes.push(write),
      construction(tags) {
        if (tags.some(tag=>String(tag).includes('\u0001') || canReference(tag))) referenceHosts.add(document);
      },
      readMarkup(node,pieces) {
        const offsets=new Map();
        let text='<svg>';
        for (const p of pieces) {
          if (p.value==null) continue;
          // parse5 reports offsets in decoded HTML. Keep original JS source
          // anchors even when quotes are escaped or holes have changed width.
          let cursor=0;
          for (const hit of p.value.matchAll(/[<>]/g)) {
            const at=p.raw.indexOf(hit[0],cursor);
            if (at<0) continue;
            const delta=hit[0]==='>'?1:0;
            offsets.set(text.length+hit.index+delta,p.start+at+delta);
            cursor=at+1;
          }
          text+=p.value;
        }
        text+='</svg>';
        const offset=start+node.start+1-5;
        read(parse5.parseFragment(text,{sourceCodeLocationInfo:true}),file,text,document,offset,true,
          pos=>offsets.has(pos)?start+offsets.get(pos):pos+offset);
      }
    });
  }
  for (const item of frame?.byId?.values()??[]) {
    if (!item?.runtime) continue;
    const origin=item.hint?.origin;
    let node=origin && sites.get(location(origin.file,origin.start));
    if (!node && item.namespaceURI!=='http://www.w3.org/1999/xhtml') {
      node=add({file:origin?.file??entry,document:entry,start:origin?.start??(-nodes.length-1),
        tag:item.tag,attrs:item.svgAttrs??{},namespaceURI:svgNS});
    }
    if (!node) continue;
    append(live,node,item);
    if (item.domId && item.domId!==node.attrs.id) append(ids,reference(entry,item.domId),node);
    if (svgDocument(node)) for (const [name,value] of Object.entries(item.svgAttrs??{})) edge(node,name,value);
  }
  const matches=(document,selector)=>nodes.filter(n=>n.document===document && possibleMatch(n,selector));
  const candidates=({document,query})=>query?.fresh ? [] : query?.id
    ? ids.get(reference(document,query.id))??[] : matches(document,query?.selector);
  // A setter can change who is selected later. Index the possible attributes
  // separately from the ones we observed. They are never used to bind a patch.
  for (const write of writes) {
    const name=write.name==='className'?'class':write.name;
    if (name!=='id' && name!=='class') continue;
    for (const owner of candidates(write)) {
      owner.possible??=new Map();
      if (!owner.possible.has(name)) owner.possible.set(name,new Set());
      const set=owner.possible.get(name);
      for (const value of write.values) for (const item of String(value).split(/\s+/)) set.add(item);
    }
  }
  for (const write of writes) {
    const {file,document,start,name,values}=write;
    // setAttribute(k,v) is not by itself evidence of an SVG instance.
    // Suppress only a completely generic sink in a document with no possible
    // reference host. Explicit href, URL fragments and clones remain evidence.
    if (write.generic && !referenceHosts.has(document) && !issues.has(document)) continue;
    if (name==='cloneNode') {
      const possible=candidates(write);
      for (const node of possible) {
        node.copied=true;
        if (!write.query || possible.length!==1) node.ambiguousCopy=true;
      }
      continue;
    }
    if (!['href','xlink:href'].includes(name) && !urlReferences.test(name) && !idReferences.test(name)) continue;
    const owners=candidates(write);
    if (owners.length && owners.every(n=>!svgDocument(n)) && name==='href') continue;
    const synthetic={file,document,start,attrs:{}};
    const known=write.query && owners.length===1;
    for (const value of values) edge(known?owners[0]:synthetic,name,value,!known,document);
  }
  cssReferences(files,nodes,sheets,edge,issues);
  // Declarations may gain consumers long after this frame. Keep this set
  // separate from live effects. It can widen a confirmation, never add a track.
  function selectorOwners(selectors) {
    const owners=new Set();
    for (const selector of selectors??[]) for (const node of matches(entry,selector)) {
      const instances=live.get(node);
      if (instances?.length) for (const item of instances) owners.add(item.id);
      else owners.add(node.attrs.id || node.file+'@'+node.start);
    }
    return owners;
  }
  return {sites,ids,incoming,outgoing,live,issues,dynamic,selectorOwners,entryScripts};
}


function affectedOwners(ev,graph) {
  const site=ev.hint?.origin??ev.binding;
  if (!site || !graph) return;
  const target=graph.sites.get(location(site.file,site.start));
  if (!target) return;
  const owners=new Set([ev.layerId]), edges=new Set(), done=new Set(), visiting=new Set();
  const pending=[{node:target}];
  let reason;
  while (pending.length) {
    const {node,leave}=pending.pop();
    if (leave) { visiting.delete(node); done.add(node); continue; }
    if (visiting.has(node)) { reason='SVG 引用存在循环，无法确认完整的实例影响范围'; continue; }
    if (done.has(node)) continue;
    visiting.add(node);
    pending.push({node,leave:true});
    if (node.parent) pending.push({node:node.parent});
    if (node.copied) {
      const copies=graph.live.get(node)??[];
      if (node.ambiguousCopy || copies.length<2 && !copies.some(item=>item.origin?.reusedMarkup)) {
        reason??='作者脚本可能在其他时刻复制此节点，无法确认完整的实例范围';
      } else {
        for (const item of copies) owners.add(item.id);
        edges.add({owner:node,name:'cloneNode',file:node.file,id:node.attrs.id??('@'+node.start)});
      }
    }
    const names=new Set([node.attrs.id,...node.possible?.get('id')??[],...(graph.live.get(node)??[]).map(n=>n.domId)].filter(Boolean));
    for (const id of names) {
      const key=reference(node.document,id);
      for (const pending of graph.dynamic) {
        if (dynamicReference(node,id,pending))
          reason??='动态引用的目标尚未确定，无法核实全部使用者';
      }
      for (const edge of graph.incoming.get(key)??[]) {
        if (idReferences.test(edge.name) || ['begin','end'].includes(edge.name)) continue;
        if (graph.ids.get(key)?.length!==1 || edge.uncertain || graph.issues.has(node.document))
          reason??='引用目标或样式选择器不唯一，无法核实全部使用者';
        edges.add(edge);
        const live=graph.live.get(edge.owner);
        if (live?.length) for (const item of live) owners.add(item.id);
        else owners.add(edge.owner.attrs.id || edge.owner.file+'@'+edge.owner.start);
        pending.push({node:edge.owner});
      }
    }
  }
  if (edges.size || reason) return {owners:[...owners],unknown:!!reason,reason,edges:[...edges].map(e=>({
    file:e.owner.file,start:e.owner.start,name:e.name,reference:e.file+'#'+e.id,
    use:e.owner.document===target.document && e.owner.tag==='use' && ['href','xlink:href'].includes(e.name) ?
      {fragment:e.id,owner:e.owner.attrs.id??''} : undefined
  }))};
}

function deletionIssue(files,spans,entry=spans[0]?.file) {
  const graph=referenceGraph(files,entry);
  const selected=node=>spans.some(s=>s.file===node.file && s.openStart<=node.start && node.start<s.closeEnd);
  for (const node of graph.sites.values()) if (selected(node) && node.copied)
    return '作者脚本仍可能复制此节点';
  for (const [key,definitions] of graph.ids) {
    if (!definitions.some(selected)) continue;
    if (definitions.some(node=>selected(node) && graph.dynamic.some(item=>!selected(item.owner) &&
        dynamicReference(node,node.attrs.id,item)))) return '动态引用可能仍在使用此定义';
    const outside=graph.incoming.get(key)?.find(e=>!selected(e.owner));
    if (outside) return '删除会破坏 '+outside.owner.file+' 中对 #'+outside.id+' 的引用';
  }
}

// Compare unresolved edges, including selected descendants, renamed IDs and
// external documents. Existing unrelated broken references do not block edits.
function referenceIssue(before,after,entry) {
  const a=referenceGraph(before,entry), b=referenceGraph(after,entry);
  for (const [key,uses] of b.incoming) {
    const was=a.ids.get(key)?.length??0, now=b.ids.get(key)?.length??0;
    const previous=a.incoming.get(key)?.length??0;
    if (now===0 && (was>0 || !previous) || now>1 && (now>was || uses.length>previous))
      return '修改会留下失效或歧义引用 '+uses[0].file+'#'+uses[0].id;
  }
}

module.exports={referenceGraph,affectedOwners,deletionIssue,referenceIssue};
