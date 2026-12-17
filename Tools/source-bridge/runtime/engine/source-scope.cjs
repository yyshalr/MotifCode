'use strict';
const acorn = require('acorn');
const postcss = require('postcss');
const parse5 = require('parse5');
const {EntityDecoder,DecodingMode,htmlDecodeTree}=require('entities/decode');
const tokenize = require('postcss/lib/tokenize');

// An @import qualifier can contain nested functions and quoted parentheses.
// Stay on the declaration's token stream so a comment cannot introduce a rule.
function importConditions(tokens,last,source) {
  let i=tokens.indexOf(last)+1;
  const result={};
  const word=key=>tokens[i]?.[0]==='word' && tokens[i][1].toLowerCase()===key;
  function params() {
    const open=tokens[i], start=open?.[2];
    if (start!==tokens[i-1][3]+1) return;
    if (open[0]==='brackets') {i++;return open[1].slice(1,-1);}
    if (open[0]!=='(') return;
    let depth=1;
    while (++i<tokens.length) {
      const token=tokens[i];
      if (token[0]==='(') depth++;
      if (token[0]===')' && --depth===0) {i++;return source.slice(start+1,token[2]);}
    }
  }
  if (word('layer')) {i++;result.layer=params()??'';}
  if (word('supports')) {i++;result.supports=params();}
  if (tokens[i]) result.media=source.slice(tokens[i][2]).replace(/;$/,'').trim();
  return result;
}

// PostCSS gives us the declaration/import context. Token positions are
// relative to the original text, including comments and author whitespace.
function cssReferences(text) {
  const root=postcss.parse(text,{from:undefined}), refs=[];
  const css=root.source.input.css, prefix=text.length-css.length;
  root.walk(node=>{
    const imported=node.type==='atrule' && /^import$/i.test(node.name) && node.parent===root;
    if (!imported && node.type!=='decl') return;
    const {start,end}=node.source;
    const source=css.slice(start.offset,end.offset);
    const lexer=tokenize(new postcss.Input(source));
    const tokens=[];
    while(!lexer.endOfFile()) {
      const token=lexer.nextToken();
      if (token[0]!=='comment' && token[0]!=='space') tokens.push(token);
    }
    function add(token,skip,ref,last=token) {
      if (!ref) return;
      const startAt=prefix+start.offset+token[2]+skip;
      const site={ref,start:startAt,end:startAt+ref.length,imported};
      if (imported) {
        site.rule={start:prefix+start.offset,end:prefix+end.offset,
          ...importConditions(tokens,last,source)};
      }
      refs.push(site);
    }
    if (imported && tokens[1]?.[0]==='string') {
      add(tokens[1],1,tokens[1][1].slice(1,-1));
      return;
    }
    for (let i=1;i<tokens.length && (!imported || i===1);i++) {
      const [kind,name,,last]=tokens[i], open=tokens[i+1], value=tokens[i+2];
      if (kind!=='word' || !/(?:^|[,\s])url$/i.test(name) || open?.[2]!==last+1) continue;
      if (open[0]==='brackets') {
        const m=/^\((\s*)([^\s()'"]+)\s*\)$/.exec(open[1]);
        if (m) add(open,1+m[1].length,m[2]);
      } else if (open[0]==='(' && value?.[0]==='string' && tokens[i+3]?.[0]===')') {
        add(value,1,value[1].slice(1,-1),tokens[i+3]);
      }
    }
  });
  return refs;
}

function parseScript(file, text, module, inferModule = false) {
  try { return acorn.parse(text,{ecmaVersion:'latest',sourceType:module?'module':'script'}); }
  catch (error) {
    if (module || !inferModule || !/\.js$/i.test(file)) throw error;
    return acorn.parse(text,{ecmaVersion:'latest',sourceType:'module'});
  }
}

// ESM imports and import.meta.url use the module location. Browser fetch,
// Audio and document.baseURI are relative to the page even in a nested module.
function resourceBase(call, file, page) {
  if (call?.type!=='CallExpression' && call?.type!=='NewExpression') return null;
  const callee=call.callee;
  const name=callee.type==='Identifier' ? callee.name :
    callee.type==='MemberExpression' && !callee.computed &&
      ['window','self','globalThis'].includes(callee.object.name) ? callee.property.name : null;
  if (name==='fetch' || name==='Audio') return page;
  // Relative Three loaders resolve a literal asset at the document URL.
  if (call.type==='CallExpression' && callee.type==='MemberExpression' && !callee.computed &&
      ['load','loadAsync'].includes(callee.property.name) &&
      typeof call.arguments[0]?.value==='string' &&
      /\.(?:glb|gltf|png|jpe?g|avif|webp|gif|bmp)(?:[?#]|$)/i.test(call.arguments[0].value)) return page;
  if (name!=='URL') return null;
  const base=call.arguments[1];
  if (base?.type!=='MemberExpression' || base.computed) return null;
  if (base.object.type==='MetaProperty' && base.object.meta.name==='import' &&
      base.object.property.name==='meta' && base.property.name==='url') return file;
  if (base.object.name==='document' && ['baseURI','URL','location'].includes(base.property.name) ||
      base.object.name==='location' && base.property.name==='href') return page;
  return null;
}

function localReference(from, ref) {
  if (typeof ref !== 'string' || !ref || ref.startsWith('#')) return null;
  try {
    const base='https://source.invalid/'+from.split('/').map(encodeURIComponent).join('/');
    const url=new URL(ref,base);
    return url.origin==='https://source.invalid' ? decodeURIComponent(url.pathname.slice(1)) : null;
  } catch { return null; }
}

// Follow static local references. A second HTML entry can use the same object/parameter IDs.
function sourceScope(files, entry) {
  const modules = new Set();
  if (!entry) return {files,modules};
  if (!Object.hasOwn(files,entry)) throw Object.assign(Error('Unknown source entry: '+entry), {code:'NOT_FOUND'});
  const active = new Set([entry]);
  function include(from, ref, isModule = false) {
    const file=localReference(from,ref);
    if (file!==null && Object.hasOwn(files,file)) {
      active.add(file);
      if (isModule) modules.add(file);
    }
  }
  function style(file, text) {
    let refs;
    try { refs=cssReferences(text); } catch { return; } // Source validation reports syntax errors.
    for (const {ref,imported} of refs) if (imported) include(file,ref);
  }
  function script(file, text, module) {
    let ast;
    try { ast=parseScript(file,text,module,file===entry); } catch { return; }
    if (ast.sourceType==='module' && /\.m?js$/i.test(file)) modules.add(file);
    const pending=[ast];
    while (pending.length) {
      const node=pending.pop();
      if (!node || typeof node!=='object') continue;
      if (['ImportDeclaration','ImportExpression','ExportNamedDeclaration','ExportAllDeclaration'].includes(node.type))
        include(file,node.source?.value,true);
      for (const child of Object.values(node)) if (child && typeof child==='object') pending.push(child);
    }
  }
  for (const file of active) {
    const text = files[file];
    if (/\.css$/i.test(file)) style(file,text);
    if (/\.(?:m?js|cjs)$/i.test(file)) script(file,text,modules.has(file)||/\.mjs$/i.test(file));
    if (!/\.(?:html?|svg)$/i.test(file)) continue;
    const visit = node => {
      const attrs=Object.fromEntries((node.attrs||[]).map(a=>[a.name,a.value]));
      if (node.tagName === 'script') {
        if (attrs.src) include(file,attrs.src,attrs.type==='module');
        else script(file,node.childNodes?.map(n=>n.value).join('')||'',attrs.type==='module');
      }
      if (node.tagName === 'style') style(file,node.childNodes?.map(n=>n.value).join('')||'');
      if (node.tagName === 'link' && attrs.rel?.toLowerCase().split(/\s+/).includes('stylesheet')) include(file,attrs.href);
      if (['img','image','use','object'].includes(node.tagName)) {
        const ref=attrs.src ?? attrs.href ?? attrs.data;
        if (/\.svg(?:[#?]|$)/i.test(ref||'')) include(file,ref);
      }
      for (const child of node.childNodes||[]) visit(child);
    };
    // The preview CSP enforces base-uri 'none'; local references use the entry URL.
    visit(parse5.parse(text));
  }
  return {files:Object.fromEntries([...active].map(f=>[f,files[f]])),modules};
}
// Static document URLs in string-producing JS. A computed clock in the
// fragment does not make the resource path itself dynamic.
function markupText(node) {
  if (!['Literal','TemplateElement'].includes(node.type)) return '';
  const raw=node.type==='TemplateElement'?node.value.raw:node.value;
  // Blanking inert spans retains UTF-16 offsets in the author's literal.
  if (typeof raw!=='string') return '';
  return raw.replace(/<!--[\s\S]*?(?:-->|$)|<!\[CDATA\[[\s\S]*?(?:\]\]>|$)/g,m=>' '.repeat(m.length));
}

function* elements(doc) {
  const stack=[doc];
  while (stack.length) {
    const node=stack.pop();
    if (node.tagName) yield node;
    for (let i=(node.childNodes?.length??0)-1;i>=0;i--) stack.push(node.childNodes[i]);
  }
}

function* componentFrames(raw) {
  if (!/<iframe\b/i.test(raw)) return;
  for (const node of elements(parse5.parseFragment(raw,{sourceCodeLocationInfo:true}))) {
    if (node.tagName!=='iframe') continue;
    const attrs=Object.fromEntries(node.attrs.map(a=>[a.name,a.value]));
    yield {attrs,site:node.sourceCodeLocation?.attrs};
  }
}

function literalAttribute(text,location) {
  if (!location) return;
  const attr=text.slice(location.startOffset,location.endOffset);
  const prefix=/^[\w:-]+\s*=\s*(['"]?)/.exec(attr);
  if (!prefix) return;
  return {start:location.startOffset+prefix[0].length,value:attr.slice(prefix[0].length,prefix[1]?-1:undefined)};
}

// Each decoded index must point to the same UTF-16 boundary in the author
// text, even when entities are only used for some of the delimiters.
function attributeOffsets(raw,decoded) {
  if (raw===decoded) return index=>index;
  const offsets=new Uint32Array(decoded.length+1);
  let index=0;
  const decoder=new EntityDecoder(htmlDecodeTree,code=>{index+=code>0xffff?2:1;});
  for (let i=0;i<raw.length;) {
    offsets[index]=i;
    if (raw[i]==='&') {
      decoder.startEntity(DecodingMode.Attribute);
      let size=decoder.write(raw,i+1);
      if (size<0) size=decoder.end();
      if (size>0) {i+=size;continue;}
    }
    if (raw[i]==='\r' && raw[i+1]==='\n') i++;
    i++;
    index++;
  }
  offsets[index]=raw.length;
  return position=>index===decoded.length ? offsets[position] : undefined;
}

// Map an inner stylesheet URL back through the outer srcdoc attribute.
// A repeated URL in a comment or ordinary text must not become a patch site.
function* frameReferences(raw,base) {
  for (const {attrs,site} of componentFrames(raw)) {
    const {src,srcdoc}=attrs;
    if (srcdoc==null) {
      const url=literalAttribute(raw,site?.src);
      if (url && src===url.value) yield {ref:src,start:base+url.start,end:base+url.start+src.length};
      continue;
    }
    const outer=literalAttribute(raw,site?.srcdoc);
    if (!outer || !Object.hasOwn(attrs,'sandbox')) continue;
    const locate=attributeOffsets(outer.value,srcdoc);
    for (const node of elements(parse5.parse(srcdoc,{sourceCodeLocationInfo:true}))) {
      if (node.tagName!=='link' || !node.attrs.some(a=>a.name==='rel' && /(?:^|\s)stylesheet(?:\s|$)/i.test(a.value))) continue;
      const url=literalAttribute(srcdoc,node.sourceCodeLocation?.attrs?.href);
      const ref=node.attrs.find(a=>a.name==='href')?.value;
      if (!url || !ref) continue;
      const start=locate(url.start), end=locate(url.start+url.value.length);
      if (start==null || end==null) throw Error('无法核对内嵌样式的源码位置');
      yield {ref,start:base+outer.start+start,end:base+outer.start+end};
    }
  }
}

function markupReferences(node) {
  const raw=markupText(node);
  if (!raw.includes('<')) return [];
  const base=node.start+(node.type==='Literal'?1:0);
  const items=[...frameReferences(raw,base)];
  const pattern=/<(?:image|img|video|audio|use|source)\b[^>]*?\s(?:src|href|xlink:href)\s*=\s*(['"])([^'"]+?)(?:\1|(?=#t=$))/gi;
  for (const m of raw.matchAll(pattern)) {
    const ref=m[2],end=base+m.index+m[0].length-(m[0].endsWith(m[1])?1:0);
    items.push({ref,start:end-ref.length,end});
  }
  return items.sort((a,b)=>a.start-b.start);
}

module.exports = {sourceScope,parseScript,localReference,resourceBase,markupText,markupReferences,cssReferences,componentFrames};
