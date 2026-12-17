'use strict';

const {createHash} = require('node:crypto');
const {walkScript} = require('./source-graph.cjs');
const {embedded,parseMarkup} = require('./source-syntax.cjs');

function jsScripts(file,src,acorn) {
  if (!acorn || typeof src !== 'string') return [];
  const scripts = [];
  if (/\.(?:m?js|cjs)$/i.test(file)) scripts.push({code:src,baseOffset:0});
  else if (/\.(?:html?|svg)$/i.test(file) && /<script\b/i.test(src)) {
    function visit(node) {
      if (node.tagName === 'script' && node.sourceCodeLocation?.startTag) {
        const attrs = Object.fromEntries(node.attrs.map(attr=>[attr.name,attr.value]));
        if (!attrs.src && /^(?:module|(?:text|application)\/javascript)?$/i.test(attrs.type ?? '')) {
          const {text,start} = embedded(node,src);
          scripts.push({code:text,baseOffset:start});
        }
      }
      for (const child of node.childNodes ?? []) visit(child);
    }
    visit(parseMarkup(file,src,()=>{}));
  }
  return scripts.flatMap(script => {
    for (const sourceType of ['module', 'script']) {
      try {
        return [{ ...script, ast: acorn.parse(script.code, { ecmaVersion: 'latest', sourceType, allowReturnOutsideFunction: true }) }];
      } catch {
        continue;
      }
    }
    return [];
  });
}

const NS = 'http://www.w3.org/2000/svg';
const method = node => node?.computed ? node.property?.value : node?.property?.name;

function selectorQuery(node) {
  const key = method(node?.callee);
  const selector = node?.arguments?.[0]?.value;
  if (typeof selector !== 'string' || node.callee?.object?.name !== 'document') return null;
  if (key === 'getElementById') return {id:selector};
  if (key !== 'querySelector') return null;
  const parts = /^([a-z][\w-]*)?(?:#([\w-]+))?(?:\.([\w-]+))?$/i.exec(selector.trim());
  return parts && selector.trim() ? {tag:parts[1],id:parts[2],className:parts[3]} : null;
}

// Keep the DOM untouched, even in the isolated instrumented document. An object
// reference identifies the created node, never its child index, CSS selector or ID.
function traceDOM({ast,baseOffset=0,file,source,entries,insertions,attribute}) {
  // Capture the Animation object returned by the call itself. This is
  // instrumented source only. A cancelled result is absent from getAnimations().
  if (source.includes('animate')) walkScript(ast,(node,parent)=>{
    if (node.type!=='CallExpression' || method(node.callee)!=='animate') return;
    // A terminal optional call safely yields undefined. An intervening
    // wrapper inside x?.animate(...).pause() would end short-circuiting early.
    if ((node.optional || node.callee.optional) && parent?.type!=='ChainExpression') return;
    const start=baseOffset+node.start;
    const site=JSON.stringify({file,start}).replaceAll('<','\\u003c').replaceAll('&','\\u0026');
    const lookup='globalThis['+JSON.stringify(attribute+'-effects')+']';
    insertions.push({at:start,text:'(a=>{if(a instanceof globalThis.Animation)('+lookup+
      '??=new WeakMap()).set(a,'+site+');return a})('});
    insertions.push({at:baseOffset+node.end,text:')'});
  });
  if (!source.includes('createElementNS')) return;
  const constants = new Map(), objects = new Map();
  for (const statement of ast.body) {
    const decl = statement.declaration ?? statement;
    if (decl.kind !== 'const') continue;
    for (const {id,init} of decl.declarations) {
      if (id.type !== 'Identifier' || !init) continue;
      if (init.type === 'Literal') constants.set(id.name,init.value);
      if (init.type !== 'CallExpression' || init.callee.object?.name !== 'document' ||
          method(init.callee) !== 'createElementNS' || init.arguments.length !== 2) continue;
      const [namespace,tag] = init.arguments;
      if ((namespace.value ?? constants.get(namespace.name)) !== NS ||
          !/^(g|path|circle|ellipse|rect|line|polyline|polygon|image|use|text)$/.test(tag.value)) continue;
      const start = baseOffset+init.start, index = entries.length;
      const dom = {name:id.name,at:baseOffset+statement.end,tagStart:baseOffset+tag.start,tagEnd:baseOffset+tag.end,
        writes:[],animations:[],blocked:[]};
      const stableKey = createHash('sha256').update(JSON.stringify([file,baseOffset,id.name])).digest('hex');
      entries.push({file,index,start,end:baseOffset+init.end,tag:tag.value,stableKey,dom,
        line:source.slice(0,start).split('\n').length,column:start-source.lastIndexOf('\n',start-1)});
      objects.set(id.name,dom);
      const map = 'globalThis['+JSON.stringify(attribute)+']';
      insertions.push({at:dom.at,text:';('+map+' ??= new WeakMap()).set('+id.name+',"'+index+'");'});
    }
  }
  if (!objects.size) return;
  const top = new Set(ast.body);
  walkScript(ast,(call,parent)=>{
    if (call.type !== 'CallExpression') return;
    const dom = objects.get(call.callee.object?.name);
    if (!dom) return;
    const name = method(call.callee), [key,value] = call.arguments;
    const standalone = top.has(parent) && parent.type==='ExpressionStatement' && parent.expression===call;
    if (name==='insertAdjacentHTML' && standalone && key?.value==='beforeend' && typeof value?.value==='string' &&
        /^<animate(?:Transform|Motion)?\s[^<>]*\/>$/i.test(value.value) &&
        source.slice(baseOffset+value.start+1,baseOffset+value.end-1)===value.value &&
        !/\s(?:xlink:)?href\s*=/.test(value.value)) {
      dom.animations.push({start:baseOffset+value.start+1,end:baseOffset+value.end-1,
        statementStart:baseOffset+parent.start,statementEnd:baseOffset+parent.end});
    }
    if (!['setAttribute','removeAttribute','setAttributeNS','removeAttributeNS','toggleAttribute'].includes(name)) return;
    const attr = call.arguments[name.endsWith('NS')?1:0]?.value;
    if (typeof attr !== 'string') { dom.blocked.push('*'); return; }
    if (name!=='setAttribute' || !standalone || !value || call.arguments.length!==2 || dom.writes.some(w=>w.key===attr)) {
      dom.blocked.push(attr);
      return;
    }
    dom.at = Math.max(dom.at,baseOffset+parent.end);
    const literal = value.type==='Literal' && ['string','number'].includes(typeof value.value);
    dom.writes.push({key:attr,start:baseOffset+value.start,end:baseOffset+value.end,literal,value:literal ? value.value : undefined,
      statementStart:baseOffset+parent.start,statementEnd:baseOffset+parent.end});
  });
}

const literal = value => JSON.stringify(String(value)).replaceAll('<','\\u003c').replaceAll('&','\\u0026');
const refuse = reason => ({ok:false,previewOnly:true,reason});

function planDOMAttributes(source,binding,attributes,prependTransform,convertToPath,geometry) {
  const {file,dom} = binding;
  const edits = [], extra = [];
  const add = (start,end,after) => edits.push({file,start,end,before:source.slice(start,end),after});
  const values = {...attributes};
  if (convertToPath) {
    if (dom.animations.length || dom.blocked.length)
      return refuse('该图形有独立运动或其他属性写入，无法安全替换其构造语句');
    add(dom.tagStart,dom.tagEnd,'"path"');
    for (const key of geometry) values[key]=null;
  }
  if (prependTransform) values.transform=prependTransform;
  for (const [key,value] of Object.entries(values)) {
    if (value===undefined) continue;
    if (dom.blocked.includes('*') || dom.blocked.includes(key)) return refuse('该属性有动态写入或同名赋值');
    const write=dom.writes.find(w=>w.key===key);
    if (write && !write.literal) return refuse('该属性由 JavaScript 表达式写入，可通过动画叠加');
    if (value==null || value==='') {
      if (write) add(write.statementStart,write.statementEnd,'');
      else if (binding.attributes?.[key]!=null) return refuse('没有可删除的独立属性声明');
    } else if (write) {
      let text=literal(value);
      if (prependTransform && key==='transform') text=literal(prependTransform+' '+write.value);
      add(write.start,write.end,text);
    } else {
      if (binding.attributes?.[key]!=null) return refuse('未能验证运行时属性的赋值来源');
      extra.push(dom.name+'.setAttribute('+literal(key)+', '+literal(value)+');');
    }
  }
  if (extra.length) add(dom.at,dom.at,';\n'+extra.join('\n'));
  return {ok:true,edits};
}

module.exports={traceDOM,planDOMAttributes,jsScripts,selectorQuery};
