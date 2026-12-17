'use strict';

const acorn=require('./runtime/node_modules/acorn');
const {walkScript}=require('./runtime/engine/source-graph.cjs');
const {jsScripts,selectorQuery}=require('./runtime/engine/dom-bindings.cjs');
const {parse:parseCSS}=require('./runtime/node_modules/postcss');
const {projectTransform,applyPoint}=require('./runtime/engine/transform-engine.cjs');

const htmlNS='http://www.w3.org/1999/xhtml';
const htmlProperties=new Set(['opacity','transform','color','background-color','border-radius','width','height','left','top','mix-blend-mode','visibility']);
const voidTags=new Set('area base br col embed hr img input link meta param source track wbr'.split(' '));
const excluded=new Set('base head link meta noscript param script source style template title track'.split(' '));
const decline=reason=>({ok:false,previewOnly:true,reason});
function unbound(reason) { throw Object.assign(Error(reason),{code:'UNBOUND_STRUCTURE'}); }

// The parser can introduce body, tbody, etc. They count in children, but only
// authored openings are writable. Never interpret a foreign namespace as HTML.
function htmlElements(doc) {
  const html=doc.childNodes.find(n=>n.tagName==='html' && n.namespaceURI===htmlNS);
  const body=html?.childNodes.find(n=>n.tagName==='body');
  const elements=new Map();
  function walk(node,path) {
    if (node.namespaceURI!==htmlNS || excluded.has(node.tagName)) return;
    const loc=node.sourceCodeLocation?.startTag;
    if (loc) {
      const attrs=Object.fromEntries(node.attrs.map(a=>[a.name,a.value]));
      elements.set(loc.startOffset,{node,path,attrs});
    }
    let index=0;
    for (const child of node.childNodes || []) if (child.tagName) walk(child,[...path,index++]);
  }
  if (body) walk(body,[]);
  return elements;
}

function normalizeHTMLValue(key,value) {
  if (!htmlProperties.has(key) || (typeof value!=='string' && !Number.isFinite(value))) return null;
  const text=String(value).trim();
  if (!text || /[;{}!\\]|\/\*|\b(?:var|url|env)\s*\(/i.test(text)) return null;
  if (key==='mix-blend-mode') return /^(normal|multiply|screen|overlay|darken|lighten|color-dodge|color-burn|hard-light|soft-light|difference|exclusion|hue|saturation|color|luminosity)$/.test(text) ? text : null;
  if (key==='visibility') return /^(visible|hidden|collapse)$/.test(text) ? text : null;
  if (key==='opacity') return /^[+-]?(?:\d*\.)?\d+$/.test(text) && +text>=0 && +text<=1 ? text : null;
  if (key==='transform') {
    if (text==='none') return text;
    let rest=text;
    while (rest) {
      const m=/^(matrix|translate[XY]?|scale[XY]?|rotate|skew[XY]?)\(([^()]*)\)/i.exec(rest);
      if (!m) return null;
      const args=m[2].split(',').map(s=>s.trim()), fn=m[1].toLowerCase();
      const count=fn==='matrix'?6:['translate','scale','skew'].includes(fn)?2:1;
      if (args.length>count || (count===6 && args.length!==6)) return null;
      for (const arg of args) {
        const part=/^([-+]?(?:\d*\.)?\d+(?:e[-+]?\d+)?)([a-z%]*)$/i.exec(arg);
        if (!part || !Number.isFinite(+part[1])) return null;
        const unit=part[2].toLowerCase();
        if (!unit && +part[1]===0) continue;
        if (fn.startsWith('translate') ? !/^(px|em|rem|%|vw|vh)$/.test(unit) :
            /^(rotate|skew)/.test(fn) ? !/^(deg|rad|grad|turn)$/.test(unit) : !!unit) return null;
      }
      rest=rest.slice(m[0].length).trim();
    }
    return text;
  }
  if (key==='color' || key==='background-color')
    return /^(?:#[\da-f]{3,4}|#[\da-f]{6}(?:[\da-f]{2})?|[a-z]+|(?:rgba?|hsla?|hwb|lab|lch|oklab|oklch|color)\([\w.,+%\s\/-]+\))$/i.test(text) ? text : null;
  const length=/^([-+]?(?:\d*\.)?\d+)(px|em|rem|%|vw|vh|vmin|vmax|pt|cm|mm|in|ch|ex)?$/i;
  const parts=text.split(/\s+/);
  if (parts.length>(key==='border-radius'?4:1)) return null;
  const result=[];
  for (const item of parts) {
    const match=length.exec(item);
    if (!match || !Number.isFinite(+match[1]) || (+match[1]<0 && !['top','left'].includes(key))) return null;
    result.push(match[2] ? item : item+'px');
  }
  return result.join(' ');
}

// A JS-driven inline value does not appear in getAnimations(). Compare this
// property only, so a running transform does not block a new opacity track.
function inlineDriverChanged(ev,key) {
  if (!ev.node?.svgAttrs) return false;
  const live=ev.node.svgAttrs.style ?? '';
  const source=ev.binding.element.attrs.style ?? '';
  if (live===source) return false;
  function values(text) {
    return parseCSS(text,{from:undefined}).nodes.filter(n=>n.type==='decl' &&
      (n.prop===key || n.prop==='all' || key==='background-color' && n.prop==='background' ||
       key==='border-radius' && /^border-.*-radius$/.test(n.prop) ||
       ['left','top'].includes(key) && n.prop==='inset' || key==='transform' && n.prop==='-webkit-transform'))
      .map(n=>[n.prop,n.value,n.important]);
  }
  try { return JSON.stringify(values(live))!==JSON.stringify(values(source)); }
  catch { return true; }
}

function declarations(ev) {
  const style=ev.binding?.element?.attrs.style ?? '';
  const root=parseCSS(style,{from:undefined});
  if (root.nodes.some(n=>!['comment','decl'].includes(n.type))) throw Error('非内联声明');
  return root;
}
function isHTMLImportant(ev,key) {
  if (ev.node?.matchedStyles?.[key]==='important') return true;
  try { return declarations(ev).nodes.some(n=>n.prop?.toLowerCase()===key && n.important); }
  catch { return true; }
}

function escape(value) {
  return value.replaceAll('&','&amp;').replaceAll('"','&quot;').replaceAll('<','&lt;');
}
function setAttribute(source,node,key,value) {
  const loc=node.sourceCodeLocation.startTag;
  const attr=loc.attrs?.[key];
  const start=attr?.startOffset ?? loc.startOffset+1+node.tagName.length;
  const end=attr?.endOffset ?? start;
  return {start,end,before:source.slice(start,end),after:(attr?'':' ')+key+'="'+escape(value)+'"'};
}

function layoutIssue(ev,key) {
  const computed=ev.node?.computedStyles ?? {};
  if (['left','top'].includes(key) && computed.position==='static') return '静态布局不应用定位偏移';
  if (['width','height','transform'].includes(key) && computed.display==='inline' &&
      !['img','canvas','video','input','iframe'].includes(ev.binding?.tag ?? ev.node?.tag)) return '行内布局不应用此属性';
  return null;
}

// CSS applies translate independently of transform. This lets a layout's
// percentage transform or running animation keep its own coordinate system.
function independentTranslation(ev,css,matrix) {
  const {computedStyles:style,matchedStyles}=ev.node ?? {};
  if (!style) return false;
  if (matrix.slice(0,4).some((v,i)=>Math.abs(v-[1,0,0,1][i])>1e-9) ||
      ev.binding?.html && inlineDriverChanged(ev,'translate') || style.rotate!=='none' || style.scale!=='none' || matchedStyles?.translate || ev.driven?.has('translate')) return false;
  const declarations=css.nodes.filter(n=>n.prop?.toLowerCase()==='translate');
  if (declarations.length>1 || (!declarations.length && style.translate!=='none')) return false;
  const existing=declarations[0];
  const current=existing?.value===undefined || existing.value==='none' ? ['0px','0px'] : existing.value.split(/\s+/);
  if (current.length>2 || !current.every(p=>/^[-+]?(?:\d*\.)?\d+px$/.test(p))) return false;
  const value=[matrix[4]+parseFloat(current[0]),matrix[5]+parseFloat(current[1]??'0')].map(n=>Number(n.toFixed(8))+'px').join(' ');
  return {existing,value};
}

function planHTMLStyle(ev,values,delta) {
  const {binding:b,node,files}=ev;
  if (!b?.html || !b.element || b.element.node.tagName==='body') return decline('缺少 HTML 节点来源');
  const {file,element}=b, source=files[file];
  if (Object.hasOwn(values,'data-label') && Object.keys(values).length===1) {
    const label=String(values['data-label']).trim();
    if (!label) return decline('名称不能为空');
    return {ok:true,edits:[{file,...setAttribute(source,element.node,'data-label',label)}]};
  }
  let css,styleProperty;
  try { css=declarations(ev); }
  catch { return decline('无法解析内联样式'); }
  for (const [key,input] of Object.entries(values)) {
    if (!htmlProperties.has(key) || (ev.driven?.has(key) && !(key==='transform' && delta))) return decline('该属性没有独立的 CSS 写入范围');
    const computed=node?.computedStyles ?? {};
    const issue=layoutIssue(ev,key);
    if (issue) return decline(issue);
    const scripted=inlineDriverChanged(ev,key);
    if (scripted && !(key==='transform' && delta)) return decline('此内联属性已经由脚本更新');
    const items=css.nodes.filter(n=>n.prop?.toLowerCase()===key);
    if (items.length>1) return decline('同一属性有多项层叠声明');
    const existing=items[0];
    let value=normalizeHTMLValue(key,input);
    if (key==='transform' && delta) {
      const parent=node?.svgParentMatrix;
      if (!Array.isArray(parent) || parent.length!==6) return decline('缺少可证实的二维布局坐标');
      let matrix;
      try { matrix=projectTransform({delta,parentWorldMatrix:parent}).matrix; }
      catch { return decline('无法转换 HTML 父级坐标'); }
      if (matrix.every((v,i)=>v===[1,0,0,1,0,0][i])) return decline('没有变换增量');
      if (matrix[0]!==1 || matrix[1]!==0 || matrix[2]!==0 || matrix[3]!==1) {
        const origin=/^([-+.\d]+)px\s+([-+.\d]+)px(?:\s+0px)?$/.exec(computed['transform-origin']);
        if (!origin || !origin.slice(1).every(n=>Number.isFinite(+n))) return decline('未确认 CSS 变换原点');
        const x=+origin[1], y=+origin[2], point=applyPoint(matrix,{x,y});
        matrix[4]=point.x-x;
        matrix[5]=point.y-y;
      }
      // Keep percentage/relative units from the inline source. Never bake a
      // stylesheet's responsive or script-driven base into a sampled matrix.
      if (scripted || ev.driven?.has(key) || (!existing && computed.transform && computed.transform!=='none')) {
        const displacement=independentTranslation(ev,css,matrix);
        if (!displacement) return decline('无法确认原变换的组合范围，未覆盖现有样式或动画');
        styleProperty='translate';
        if (displacement.existing) displacement.existing.value=displacement.value;
        else css.append({prop:'translate',value:displacement.value});
        continue;
      }
      const base=existing?.value || 'none';
      if (!normalizeHTMLValue('transform',base)) return decline('原变换不是可组合的二维 CSS 变换');
      value='matrix('+matrix.map(v=>Number(v.toPrecision(15))).join(', ')+')'+(base==='none'?'':' '+base);
    }
    if (value==null) return decline('需要有效的 CSS 属性值与单位');
    if (!existing) css.append({prop:key,value});
    const decl=existing ?? css.last;
    decl.value=value;
    if (node?.matchedStyles?.[key]==='important') decl.important=true;
  }
  return {ok:true,edits:[{file,styleProperty,...setAttribute(source,element.node,'style',css.toString())}]};
}

function checkedSpan(element,source) {
  const {node}=element, loc=node.sourceCodeLocation;
  if (!loc?.startTag || (!loc.endTag && !voidTags.has(node.tagName)) || node.tagName==='body')
    unbound('HTML 结构操作需要独立闭合的元素');
  const start=loc.startOffset,end=loc.endOffset;
  const markup=source.slice(start,end);
  function visit(child) {
    if (!child.tagName) return;
    const part=child.sourceCodeLocation;
    if (!part || part.startOffset<start || part.endOffset>end || child.namespaceURI!==htmlNS ||
        excluded.has(child.tagName) || /^(iframe|object|embed|form|input|button|select|textarea)$/.test(child.tagName) ||
        child.tagName.includes('-') || child.attrs.some(a=>/^on|^is$/.test(a.name) ||
          (a.name==='href' && /^\s*javascript:/i.test(a.value))))
      unbound('无法安全移动含活动内容、隐式节点或跨命名空间的 HTML 片段');
    child.childNodes.forEach(visit);
  }
  visit(node);
  return {start,end,markup,node};
}

function duplicateHTML(spans,source) {
  const ids=new Map(), used=new Set();
  function collect(node) {
    if (!node.tagName) return;
    const id=node.attrs.find(a=>a.name==='id')?.value;
    if (id!=null) {
      if (!id || ids.has(id) || /\s/.test(id)) unbound('副本包含无法区分的 HTML ID');
      let next=id+'-copy', suffix=1;
      while (source.includes(next) || used.has(next)) next=id+'-copy-'+(++suffix);
      ids.set(id,next);
      used.add(next);
    }
    node.childNodes.forEach(collect);
  }
  spans.forEach(s=>collect(s.node));
  return spans.map(span=>{
    const changes=[];
    function patch(node) {
      if (!node.tagName) return;
      for (const {name,value} of node.attrs) {
        let next=value;
        if (name==='id') next=ids.get(value);
        else if (/^(for|headers|list|aria-(labelledby|describedby|controls|owns|flowto|activedescendant|details|errormessage))$/.test(name))
          next=value.replace(/\S+/g,id=>ids.get(id)??id);
        else if (name==='href' && value.startsWith('#') && ids.has(value.slice(1))) next='#'+ids.get(value.slice(1));
        else if (name==='style' && /url\(/i.test(value) && [...ids.keys()].some(id=>value.includes('#'+id)))
          unbound('内联样式引用另一个待复制元素');
        if (next!==value) changes.push(setAttribute(source,node,name,next));
      }
      node.childNodes.forEach(patch);
    }
    patch(span.node);
    let result=span.markup;
    for (const edit of changes.sort((a,b)=>b.start-a.start))
      result=result.slice(0,edit.start-span.start)+edit.after+result.slice(edit.end-span.start);
    return result;
  });
}

// querySelector binds the first matching element. A passive copy added after
// the owner is safe, but moving it ahead or deleting the owner can transfer an
// existing script to a different object. Compare actual source nodes, not paths.
function protectSelectorOwners(session,spans,order) {
  const elements=[...session.frame.html.entries()];
  const inside=([start],span)=>start>=span.start && start<span.end;
  const first=Math.min(...spans.map(s=>s.start));
  const changed=elements.filter(item=>spans.some(span=>inside(item,span)));
  const retained=elements.filter(item=>!changed.includes(item));
  const after=[...retained.filter(([start])=>start<first),
    ...order.flatMap(span=>changed.filter(item=>inside(item,span))),
    ...retained.filter(([start])=>start>=first)];
  for (const [file,src] of Object.entries(session.project.workspace.files)) {
    if (typeof src!=='string' || !/(querySelector|getElementById)/.test(src) ||
        file!==session.project.entry && !/\.[cm]?js$/i.test(file)) continue;
    for (const {ast} of jsScripts(file,src,acorn)) walkScript(ast,node=>{
      if (node.type!=='CallExpression') return;
      const query=selectorQuery(node);
      if (!query) return;
      const match=([,{node,attrs}])=>(!query.tag || query.tag.toLowerCase()===node.tagName) &&
        (!query.id || query.id===attrs.id) && (!query.className || attrs.class?.split(/\s+/).includes(query.className));
      const owner=elements.find(match), next=after.find(match);
      if (next && next!==owner) unbound('此操作会把已有脚本的选择器绑定到另一个元素');
    });
  }
}

function planHTMLStructure(session,method,params) {
  const selected=[...params.structureTargets.values()];
  if (!selected.every(ev=>ev.binding?.html && ev.binding.element && ev.node.runtime) ||
      !['layer.delete','layer.duplicate','layer.reorder'].includes(method) || params.targetParentId)
    unbound('只支持当前帧有唯一来源的 HTML 元素及同级排序');
  const file=session.project.entry, source=session.project.workspace.files[file];
  const ranges=selected.map(ev=>checkedSpan(ev.binding.element,source));
  const roots=ranges.filter(a=>!ranges.some(b=>b!==a && b.start<a.start && b.end>=a.end));
  if (method==='layer.delete') {
    protectSelectorOwners(session,roots,[]);
    return {ok:true,edits:roots.map(({start,end,markup})=>({file,start,end,before:markup,after:''}))};
  }
  if (method==='layer.duplicate') {
    const copies=duplicateHTML(roots,source);
    return {ok:true,edits:roots.map(({end},i)=>({file,start:end,end,before:'',after:copies[i]}))};
  }
  const element=selected[0].binding.element;
  const siblings=element.node.parentNode.childNodes.filter(n=>n.tagName);
  const from=siblings.indexOf(element.node);
  const to=Number.isInteger(params.targetIndex) ? params.targetIndex :
    params.direction==='up' ? from+1 : params.direction==='down' ? from-1 : -1;
  if (from<0 || from===to || to<0 || to>=siblings.length) return {ok:false,reason:'没有可移动的同级元素'};
  const first=Math.min(from,to);
  const live=new Map([...session.frame.byId.values()].filter(n=>n?.hint?.origin.html).map(n=>[n.hint.start,n]));
  const slots=siblings.slice(first,Math.max(from,to)+1).map(node=>{
    const start=node.sourceCodeLocation?.startOffset;
    const item=session.frame.html.get(start), target=live.get(start);
    if (!item || !target?.runtime || JSON.stringify(item.path)!==JSON.stringify(target.elementPath))
      unbound('HTML 同级顺序与当前画面不一致');
    return checkedSpan(item,source);
  });
  for (let i=1;i<slots.length;i++) {
    if (slots[i-1].end>slots[i].start || source.slice(slots[i-1].end,slots[i].start).trim())
      unbound('同级元素之间含有独立文本或生成内容');
  }
  const order=slots.slice();
  order.splice(to-first,0,...order.splice(from-first,1));
  protectSelectorOwners(session,slots,order);
  return {ok:true,edits:slots.map(({start,end,markup},i)=>({
    file,start,end,before:markup,after:order[i].markup,movedFrom:order[i].start
  }))};
}

module.exports={independentTranslation,inlineDriverChanged,planHTMLStructure,setAttribute,layoutIssue,htmlNS,htmlProperties,htmlElements,normalizeHTMLValue,isHTMLImportant,planHTMLStyle};
