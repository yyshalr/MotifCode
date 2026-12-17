'use strict';

const { createHash } = require('node:crypto');
const path = require('node:path').posix;
const acorn = require('acorn');
const {parseMarkup,embedded,validateSource} = require('./source-syntax.cjs');
const postcss = require('postcss');
const propertyAdapters = [require('./gsap.cjs').gsapProperties];

const stableId = /^[a-zA-Z_][a-zA-Z0-9_-]*$/;
const hexColor = /^#(?:[\da-f]{3}|[\da-f]{4}|[\da-f]{6}|[\da-f]{8})$/i;
const {sourceScope,parseScript} = require('./source-scope.cjs');
const {buildSourceGraph} = require('./source-graph.cjs');
const {validValue, cssType, offsetValue, shorthandFields} = require('./css-values.cjs');

function located(message, file, loc) {
  return Object.assign(new Error(message), {code:'SYNTAX',file, line: loc.line, column: loc.column});
}

function validateReplacement(p, raw) {
  if (!p.editable || (p.occupiedOffsets && p.occupiedOffsets.includes(offsetValue(String(raw)))) || !validLiteral(p,raw) || !(p.consumers||[]).every(c=>validValue(c,raw)))
    throw Object.assign(located('Value outside editable type or range: ' + p.id, p.file, p), {code:p.editable?'INVALID_VALUE':'READ_ONLY'});
}

function fields(node) {
  if (node?.type !== 'ObjectExpression') return null;
  const result = new Map();
  for (const p of node.properties) {
    if (p.type !== 'Property' || p.computed || p.method || p.shorthand || p.kind !== 'init') return null;
    const key = p.key.type === 'Identifier' ? p.key.name : p.key.value;
    if (typeof key !== 'string' || result.has(key)) return null;
    result.set(key, p.value);
  }
  return result;
}

function numericLiteral(node) {
  if (node?.type === 'Literal' && typeof node.value === 'number') return node.value;
  if (node?.type === 'UnaryExpression' && node.operator === '-' && node.argument.type === 'Literal'
      && typeof node.argument.value === 'number') return -node.argument.value;
  return undefined;
}

function validLiteral(p, raw) {
  if (p.kind==='js-literal') return typeof raw==='string' && raw===raw.trim() && hexColor.test(raw);
  if (!p.jsLiteral) return validValue(p,raw);
  if (typeof raw!=='string' || !/^[\da-fxob.e_+-]+$/i.test(raw)) return false;
  try {
    const node=acorn.parseExpressionAt(raw,0,{ecmaVersion:'latest',sourceType:'module'});
    const n=numericLiteral(node);
    return node.end===raw.length && Number.isFinite(n) && n>=p.min && n<=p.max;
  } catch { return false; }
}

function annotation(node) {
  const previous = node.prev();
  return previous?.type === 'comment' ? /^@motion\s+([A-Za-z_][\w-]*)$/.exec(previous.text)?.[1] : undefined;
}

function documentIds(doc, includeHints = false) {
  const counts = new Map();
  function visit(node) {
    const names = new Set();
    for (const attr of node.attrs ?? [])
      if (attr.name === 'id' || (includeHints && attr.name === 'data-motion-id')) names.add(attr.value);
    for (const name of names) counts.set(name,(counts.get(name) ?? 0)+1);
    for (const child of node.childNodes ?? []) visit(child);
  }
  visit(doc);
  return counts;
}

// IDs belong to the parsed document, not to every place a resource is used.
// Existing conflicts are not a reason to reject an unrelated source patch.
function authorIdConflict(before,after) {
  for (const [file,text] of Object.entries(after)) {
    if (!/\.(?:html?|svg)$/i.test(file) || text===before[file]) continue;
    const count=source=>documentIds(parseMarkup(file,source,(_,message)=>{throw Error(message);}));
    const next=count(text);
    const problems=[...next].filter(([id,n])=>n>1 || !id || /[\t\n\f\r ]/.test(id));
    if (!problems.length) continue;
    const old=before[file]==null?new Map():count(before[file]);
    for (const [id,n] of problems) if (n>(old.get(id)??0))
      return file+' 中新增了'+(n>1?'重复':'无效')+'的元素 ID '+JSON.stringify(id);
  }
  return null;
}

// A revision-local index key for an ambiguous label, never a DOM selector
// or a permanent identity. Reserve every author name before assigning keys.
function rangeKey(file,start,names) {
  let key='@source/'+file+'#'+start;
  while (names.has(key)) key='@'+key;
  names.set(key,1);
  return key;
}

function analyze(input, {entry} = {}) {
  const {files,modules} = sourceScope(input,entry);
  const variableUses = new Map(), animationRecords = [], frames = new Map(), ancestry = new Map();
  const properties = [], objects = [], sources = [], styles = [], scripts = [];
  const objectsById = new Map(), ids = new Map();
  const hashes = Object.fromEntries(Object.entries(files).map(([file, text]) =>
    [file, createHash('sha256').update(text).digest('hex')]));

  const lines = new Map();
  function position(file,offset) {
    if (!lines.has(file)) lines.set(file,[0,...Array.from(files[file].matchAll(/\r\n|[\n\r]/g),m=>m.index+m[0].length)]);
    const starts=lines.get(file);
    let low=0,high=starts.length;
    while (low+1<high) {
      const mid=Math.floor((low+high)/2);
      if (starts[mid]<=offset) low=mid; else high=mid;
    }
    return {line:low+1,column:offset-starts[low]+1};
  }
  function fail(file, offset, message) {
    throw located(message, file, position(file,offset));
  }

  function add(file, start, value, data) {
    ids.set(data.id,(ids.get(data.id) ?? 0)+1);
    const p = {file, start, end: start + value.length, value, sourceHash: hashes[file],
      ...position(file,start), targets: [], selectors: [], editable: true, ...data};
    properties.push(p);
    return p;
  }

  function indexVariableUse(use) {
    for (const [,name] of use.value.matchAll(/var\(\s*(--[\w-]+)/g)) {
      if (!variableUses.has(name)) variableUses.set(name,new Set());
      variableUses.get(name).add(use);
    }
  }

  const documents=new Map(), names=new Map();
  const qualify=(file,name)=>file!==entry && /\.svg$/i.test(file) ? file+'#'+name : name;
  for (const [file,source] of Object.entries(files)) {
    if (!/\.(?:html?|svg)$/i.test(file)) continue;
    const doc=parseMarkup(file,source,(offset,message)=>fail(file,offset,message));
    documents.set(file,doc);
    for (const [name,n] of documentIds(doc,true)) {
      const key=qualify(file,name);
      names.set(key,(names.get(key)??0)+n);
    }
  }

  function markup(file) {
    const source = files[file];
    const doc=documents.get(file);
    function visit(node, ancestors) {
      const loc = node.sourceCodeLocation;
      const attrs = Object.fromEntries((node.attrs || []).map(a => [a.name, a.value]));
      const explicit = attrs['data-motion-id'];
      const preferred = explicit && stableId.test(explicit) && names.get(qualify(file,explicit))===1;
      const localId = preferred ? explicit : attrs.id || explicit;
      const dom = {tag:node.tagName,domId:attrs.id,motionId:explicit,classes:(attrs.class||'').split(/\s+/)};
      const authored=loc?.startTag && node.tagName;
      const literals=attrs.class || attrs.style || Object.keys(attrs).some(name=>
        node.namespaceURI==='http://www.w3.org/2000/svg' ? cssType(name,attrs[name],true) :
          ['width','height'].includes(name) && ['img','canvas','video'].includes(node.tagName));
      if (authored && (localId || literals)) {
        const key=localId && qualify(file,localId);
        const id=!key || names.get(key)>1 ? rangeKey(file,loc.startOffset,names) : key;
        const object = {id,...dom,file,start:loc.startOffset,end:loc.startTag.endOffset,
          sourceHash:hashes[file],compatibility:'readonly'};
        objectsById.set(id,object);
        objects.push(object);
        ancestry.set(id,ancestors);
        const identity = stableId.test(explicit||'') ? '[data-motion-id="'+explicit+'"]' :
          stableId.test(attrs.id||'') ? '#'+attrs.id : undefined;
        for (const [name,value] of Object.entries(attrs)) {
          const span = loc.attrs[name];
          if (!span || !value) continue;
          const spelling = source.slice(span.startOffset,span.endOffset);
          const prefix = /^[^\s=]+\s*=\s*(?:["'])?/.exec(spelling);
          if (!prefix || !spelling.slice(prefix[0].length).startsWith(value) || spelling.includes('&')) continue;
          const start = span.startOffset + prefix[0].length;
          if (name === 'style') {
            // PostCSS needs a rule for a declaration list. The wrapper is parser
            // input only. The source span, never this selector, owns inline edits.
            const wrapper=identity ?? '*';
            styles.push({file,start:start-wrapper.length-1,text:wrapper+'{'+value+'}',inline:object});
            continue;
          }
          const svg = node.namespaceURI === 'http://www.w3.org/2000/svg';
          if (!svg && !(['width','height'].includes(name) && ['img','canvas','video'].includes(node.tagName))) continue;
          const type = svg ? cssType(name,value,true) : {valueType:'dimension-attribute',unit:'px',min:0};
          if (!type) continue;
          if (svg && value.includes('var(')) indexVariableUse({selector:identity,value,name});
          const p=add(file,start,value,{...type,id:file+'@attr/'+(localId || loc.startOffset)+'/'+name,kind:'attribute',name,
            editable:validValue({...type,name},value),targets:[id]});
          if (p.editable) object.compatibility='native';
        }
      }
      if (node.tagName === 'style' || node.tagName === 'script') {
        const type = (attrs.type || '').trim().toLowerCase();
        if (node.tagName === 'script' && attrs.src && type === 'module')
          modules.add(path.normalize(path.join(path.dirname(file), attrs.src)));
        if (loc && !attrs.src && (!type || ['text/css','text/javascript','application/javascript','module'].includes(type))) {
          const block = {file,...embedded(node,source),module:type==='module'};
          (node.tagName === 'script' ? scripts : styles).push(block);
        }
      }
      for (const child of node.childNodes || []) visit(child,node.tagName ? [...ancestors,dom] : ancestors);
    }
    visit(doc,[]);
  }

  for (const [file, text] of Object.entries(files)) {
    let compatibility = 'readonly';
    if (/\.(?:html?|svg)$/i.test(file)) markup(file);
    else if (/\.css$/i.test(file)) styles.push({file, start: 0, text});
    else if (/\.(?:m?js|cjs)$/i.test(file)) scripts.push({file, start: 0, text, module: /\.mjs$/i.test(file)});
    else compatibility = 'unsupported';
    sources.push({file, compatibility, sourceHash: hashes[file]});
  }

  const styleRoots = styles.map(input => {
    // PostCSS strips a leading BOM before calculating token positions.
    const block = input.text.startsWith('\uFEFF') ? {...input, start:input.start + 1, text:input.text.slice(1)} : input;
    try { return {...block, root: postcss.parse(block.text, {from: undefined})}; }
    catch (e) { fail(block.file, block.start + e.input.offset, e.reason); }
  });

  // Only direct, unique definitions and simple variable consumers have a complete reference set here.
  const variables = new Map(), animations = new Map(), declarations = [];
  for (const {root} of styleRoots) {
    root.walkAtRules(/^(-webkit-)?keyframes$/i, a => {
      const name = a.params.trim();
      animations.set(name, (animations.get(name) || 0) + 1);
    });
    root.walkDecls(d => {
      if (d.prop.startsWith('--')) variables.set(d.prop, (variables.get(d.prop) || 0) + 1);
      indexVariableUse(d);
      declarations.push(d);
    });
  }

  const directRule = d => d.parent.type === 'rule' && d.parent.parent?.type === 'root';
  function variableUse(name, usage, visited = new Set()) {
    if (visited.has(name)) return null;
    const selectors = new Set();
    for (const d of variableUses.get(name) ?? []) {
      if (d.type!=='decl') {
        if (!d.selector || d.value.replace(/\s/g,'') !== 'var('+name+')') return null;
        selectors.add(d.selector);
        usage.add(d.name);
        continue;
      }
      if (!directRule(d) || d.value.replace(/\s/g,'') !== 'var('+name+')') return null;
      if (d.prop.startsWith('--')) {
        if (d.parent.selector!==':root' || variables.get(d.prop)!==1) return null;
        const aliased=variableUse(d.prop,usage,new Set([...visited,name]));
        if (!aliased) return null;
        for (const s of aliased) selectors.add(s);
      } else { selectors.add(d.parent.selector); usage.add(d.prop); }
    }
    return [...selectors];
  }

  const animationBindings = new Map();
  function animationUse(name) {
    if (animationBindings.has(name)) return animationBindings.get(name);
    const selectors = new Set();
    for (const d of declarations) {
      if (d.prop !== 'animation-name' && d.prop !== 'animation') continue;
      if (!d.value.split(/[\s,]+/).includes(name)) continue;
      if (!directRule(d)) {
        animationBindings.set(name,null);
        return null;
      }
      selectors.add(d.parent.selector);
    }
    const bindings = [...selectors];
    animationBindings.set(name,bindings);
    return bindings;
  }

  // Only expand selector forms we can match against the parsed ancestry. Dynamic
  // pseudo-classes and conditional rules require a renderer observation.
  const compound = /^(?:[\w-]+|\*)?(?:[#.][\w-]+|\[data-motion-id=["'][\w-]+["']\])*$/;
  const selectorTokens = s => s.trim().replace(/\s*>\s*/g,' > ').split(/\s+/);
  function knownSelector(selector) {
    return selector.split(',').every(s=>s.trim() && selectorTokens(s).every(t=>t==='>' || compound.test(t)));
  }
  function matches(o, selector) {
    function test(node, part) {
      const tag=/^[\w-]+/.exec(part)?.[0];
      if (tag && tag!==node.tag) return false;
      for (const token of part.match(/[#.][\w-]+|\[data-motion-id=["'][\w-]+["']\]/g)||[]) {
        if (token[0]==='#' && token.slice(1)!==node.domId) return false;
        if (token[0]==='.' && !node.classes.includes(token.slice(1))) return false;
        if (token[0]==='[' && token.slice(17,-2)!==node.motionId) return false;
      }
      return true;
    }
    const chain=[...ancestry.get(o.id),o];
    function walk(tokens, i, at) {
      if (at<0 || !test(chain[at],tokens[i])) return false;
      if (!i) return true;
      if (tokens[i-1]==='>') return i>=2 && walk(tokens,i-2,at-1);
      for (let parent=at-1;parent>=0;parent--) if (walk(tokens,i-1,parent)) return true;
      return false;
    }
    return knownSelector(selector) && selector.split(',').some(s=>{
      const tokens=selectorTokens(s);
      return walk(tokens,tokens.length-1,chain.length-1);
    });
  }

  for (const {root,file,start:base,text,inline} of styleRoots) {
    let ordinal = 0;
    root.walkAtRules(/^(-webkit-)?keyframes$/i, key=>{
      const name=key.params.trim(), id=file+'@'+(base+key.source.start.offset)+'/animation';
      const a={id,name,file,start:base+key.source.start.offset,end:base+key.source.end.offset,
        sourceHash:hashes[file],keyframes:[],editable:key.parent===root && animations.get(name)===1 && stableId.test(name)};
      const used=new Set();
      for (const rule of key.nodes||[]) {
        if (rule.type==='comment') continue;
        if (rule.type!=='rule') { a.editable=false; continue; }
        const offset=offsetValue(rule.selector), start=base+rule.source.start.offset;
        if (offset===null || used.has(offset) || files[file].slice(start,start+rule.selector.length)!==rule.selector) a.editable=false;
        used.add(offset);
        const f={id:id+'@'+start,file,start,end:base+rule.source.end.offset,selector:rule.selector,offset,properties:[],
          removeStart:annotation(rule) ? base+rule.prev().source.start.offset : start,annotations:[]};
        rule.walkComments(c=>{
          if (/^@motion\s+[A-Za-z_][\w-]*$/.test(c.text)) f.annotations.push([base+c.source.start.offset,base+c.source.end.offset]);
        });
        frames.set(rule,{a,f});
        a.keyframes.push(f);
      }
      if (!a.editable) a.reason='Ambiguous or non-literal keyframe rules';
      animationRecords.push(a);
    });
    function project(node, start, raw, info) {
      // A non-contiguous value (e.g. internal comments) must never project into a shorter raw substring.
      if (!raw || text.slice(start,start+raw.length)!==raw) return;
      info.editable = info.editable && validValue(info,raw) && info.selectors.every(knownSelector) &&
        (info.consumers||[]).every(c=>validValue(c,raw));
      const label=annotation(node);
      const id = label ? label+(info.shorthand ? '/'+info.name : '') : file+'@'+base+'/css/'+ordinal++;
      const p = add(file, base + start, raw, {...info, id});
      const targets = inline ? [inline] : objects.filter(o => (documents.has(file) ? o.file===file : !/\.svg$/i.test(o.file)) &&
        p.selectors.some(s => matches(o,s)));
      p.targets = targets.map(o => o.id);
      p.impact='static-candidates';
      if (p.editable) for (const o of targets) o.compatibility = 'native';
      return p;
    }
    root.walkRules(rule => {
      const key = rule.parent.type === 'atrule' && /^(-webkit-)?keyframes$/i.test(rule.parent.name) ? rule.parent : null;
      if (key ? key.parent.type !== 'root' : rule.parent.type !== 'root') return;
      const animation = key?.params.trim();
      const selectors = key ? animationUse(animation)?.slice() ?? null : [rule.selector];
      const frame = frames.get(rule);
      const binding = frame ? {animationId:frame.a.id,keyframeId:frame.f.id} : {};
      const editable = !key || (frame.a.editable && selectors !== null);
      if (frame && selectors===null) {frame.a.editable=false;frame.a.reason='Conditional animation binding';}
      if (key) project(rule, rule.source.start.offset, rule.selector, {
        occupiedOffsets:frame.a.keyframes.filter(k=>k!==frame.f).map(k=>k.offset),
        name: 'offset', animation, kind: 'keyframe-offset', ...binding, selectors: selectors || [], editable,
        valueType: 'offset', unit: '%', min: 0, max: 100
      });
      if (key && !validValue({valueType:'offset', min:0, max:100}, rule.selector)) return;
      for (const d of rule.nodes || []) {
        if (d.type !== 'decl') continue;
        const raw = d.value.trim();
        const offset = d.source.start.offset + d.prop.length + d.raws.between.length + d.value.indexOf(raw);
        if (!key && ['animation','transition'].includes(d.prop)) {
          if (text.slice(offset,offset+raw.length)!==raw) continue;
          for (const field of shorthandFields(d.prop,raw)) {
            const {index,value,...type}=field;
            project(d,offset+index,value,{...type,kind:inline?'inline-style':'css-rule',selectors,shorthand:d.prop,editable});
          }
          continue;
        }
        const type = cssType(d.prop, raw);
        if (!type) continue;
        const variable = d.prop.startsWith('--');
        const usage=new Set();
        const consumers = variable ? variableUse(d.prop,usage) : selectors;
        const constraints=[...usage].map(name=>({name,...cssType(name,raw)}));
        if (constraints.length) type.consumers=constraints;
        const supported = editable && (!variable || (rule.selector === ':root' && variables.get(d.prop) === 1 && consumers !== null));
        const kind = variable ? 'css-variable' : inline ? 'inline-style' : key && d.prop === 'animation-timing-function' ? 'curve'
          : key ? 'keyframe' : 'css-rule';
        const p=project(d, offset, raw, {...type, ...binding, kind, name:d.prop, animation, selectors:consumers || [], editable:supported});
        if (p && frame) frame.f.properties.push(p);
      }
    });
  }

  const parsedScripts=scripts.map(({file, start: base, text, module: isModule})=>{
    try {
      const ast=parseScript(file,text,isModule || modules.has(file),file===entry);
      return {file,base,text,ast,scene:ast.sourceType==='module' && /\.m?js$/i.test(file)};
    }
    catch (e) { fail(file, base + e.pos, e.message.replace(/ \(\d+:\d+\)$/, '')); }
  });
  for (const script of parsedScripts) {
    for (const inspect of propertyAdapters) inspect(script, {add,numericLiteral,fields});
  }
  const {actors,sourceGraph}=buildSourceGraph(parsedScripts,position);
  for (const [id,mapping] of actors) {
    if (!mapping || objectsById.has(id) || names.get(id)>1) continue;
    const {tag,definition,layerKind,animationLogic,semanticRoles}=mapping;
    const {callsite}=sourceGraph.objectSemantics[id];
    const {file,start,end}=callsite;
    const object={id,tag,classes:[],file,start,end,sourceHash:hashes[file],compatibility:'readonly',callsite,definition,layerKind,
      animationLogic,semanticRoles};
    objectsById.set(id,object);
    objects.push(object);
  }

  for (const {file, base, text, ast, scene} of parsedScripts) {
    for (const topLevel of ast.body) {
      const statement=topLevel.type==='ExportNamedDeclaration' ? topLevel.declaration : topLevel;
      if (statement?.type !== 'VariableDeclaration' || statement.kind !== 'const') continue;
      for (const declaration of statement.declarations) {
        const {name}=declaration.id;
        const literalColor=declaration.init;
        if (scene && name && literalColor?.type==='Literal' && typeof literalColor.value==='string') {
          const value=text.slice(literalColor.start+1,literalColor.end-1);
          if (value===literalColor.value && hexColor.test(value) && value===value.trim())
            add(file,base+literalColor.start+1,value,{id:file+'@js/color/'+name,kind:'js-literal',name,valueType:'color',unit:''});
        }
      }
    }
  }
  for (const p of properties) {
    if (ids.get(p.id)>1) p.id=rangeKey(p.file,p.start,ids);
    if (p.objectId && names.get(p.objectId)>1) {
      p.targets=objects.filter(o=>o.domId===p.objectId && qualify(o.file,o.domId)===p.objectId).map(o=>o.id);
      delete p.objectId;
    }
    const owner=p.targets.length===1 && objectsById.get(p.targets[0]);
    const reusable=owner && (owner.file!==entry && /\.svg$/i.test(owner.file) ||
      [...(ancestry.get(owner.id) ?? []),owner].some(n=>/^(?:defs|symbol|pattern|marker|mask|clipPath)$/i.test(n.tag)));
    p.confirmShared=!!reusable || p.targets.length!==1 ||
      ['css-variable','js-literal','curve','keyframe','keyframe-offset'].includes(p.kind) ||
      p.kind==='css-rule' && !(p.selectors.length===1 && /^#[\w-]+$/.test(p.selectors[0].trim()));
  }
  for (const {f} of frames.values()) f.properties=f.properties.map(p=>p.id);
  for (const source of sources) if (source.compatibility === 'readonly' && properties.some(p => p.file === source.file && p.editable))
    source.compatibility = 'native';
  return {properties,objects,sources,animations:animationRecords,
    ...(parsedScripts.some(s=>s.scene)?{sourceGraph}:{})};

}

module.exports = {analyze,authorIdConflict,validateReplacement,validateSource};
