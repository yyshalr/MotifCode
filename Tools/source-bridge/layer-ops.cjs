'use strict';

const {deletionIssue}=require('./reference-graph.cjs');
const { walkScript,sourceIndex,fieldName } = require('./runtime/engine/source-graph.cjs');
const { parseMarkup } = require('./runtime/engine/source-syntax.cjs');
const { parse: parseCSS } = require('./runtime/node_modules/postcss');

function escapeAttr(val) {
  return String(val ?? '').replace(/&/g, '&amp;').replace(/"/g, '&quot;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

function escapeRegExp(str) {
  return String(str).replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

let templateParser;

function setTemplateParser(acorn) {
  templateParser = acorn;
}

function findQuoteEnd(src, start, interpolate = false, markup = false) {
  for (let i = start + 1; i < src.length; i++) {
    if (src[i] === '\\') {
      if (markup && src[i+1]===src[start]) return i+1;
      i++;
      continue;
    }
    if (interpolate && src.startsWith('${', i)) {
      const expr = extractTemplateExpr(src, i);
      if (!expr) return -1;
      i = expr.innerEnd;
    } else if (src[i] === src[start]) {
      return i;
    }
  }
  return -1;
}

function extractTemplateExpr(src, startIdx) {
  if (startIdx < 0 || !src.startsWith('${', startIdx)) return null;
  const innerStart = startIdx + 2;
  if (templateParser) {
    try {
      const tokens = templateParser.tokenizer(src.slice(innerStart), { ecmaVersion: 'latest' });
      let depth = 1;
      for (const token of tokens) {
        const kind = token.type.label;
        if (kind === '{' || kind === '${') depth++;
        else if (kind === '}' && --depth === 0) {
          const innerEnd = innerStart + token.start;
          return { innerStart, innerEnd, expr: src.slice(innerStart, innerEnd) };
        }
      }
    } catch {
      // The scanner below also handles expressions in incomplete drafts.
    }
  }
  let depth = 1;
  for (let i = innerStart; i < src.length; i++) {
    const ch = src[i];
    if (ch === '"' || ch === "'" || ch === '`') {
      i = findQuoteEnd(src, i, ch === '`');
      if (i < 0) return null;
    } else if (src.startsWith('//', i)) {
      i = src.indexOf('\n', i + 2);
      if (i < 0) return null;
    } else if (src.startsWith('/*', i)) {
      i = src.indexOf('*/', i + 2);
      if (i < 0) return null;
      i++;
    } else if (ch === '{') {
      depth++;
    } else if (ch === '}' && --depth === 0) {
      return { innerStart, innerEnd: i, expr: src.slice(innerStart, i) };
    }
  }
  return null;
}

/**
 * Scan forward from `<tag` at `openStart` to find the closing `>` (or `/>`),
 * respecting quotes and JS template `${ ... }` expressions.
 */
function findOpeningTagEnd(src, openStart) {
  for (let i = openStart + 1; i < src.length; i++) {
    const ch = src[i];
    if (ch === '"' || ch === "'") {
      i = findQuoteEnd(src, i, true, true);
      if (i < 0) return null;
    } else if (src.startsWith('${', i)) {
      const expr = extractTemplateExpr(src, i);
      if (!expr) return null;
      i = expr.innerEnd;
    } else if (ch === '>') {
      return { openEnd: i + 1, selfClosing: src[i - 1] === '/' };
    } else if (ch === '<') {
      return null;
    }
  }
  return null;
}

/**
 * Given an opening `<tag ...>` at `openStart..openEnd`, find matching `</tag>` handling nested `<tag>`.
 */
function findElementClose(src, tag, openEnd, selfClosing) {
  if (selfClosing) return { closeStart: openEnd, closeEnd: openEnd };
  const name = escapeRegExp(tag);
  const tags = new RegExp(`<!--[\\s\\S]*?-->|<${name}(?=[\\s>/])|(</${name}\\s*>)`, 'gi');
  tags.lastIndex = openEnd;
  let depth = 1;
  let match;
  while ((match = tags.exec(src))) {
    if (match[1]) {
      if (--depth === 0) return { closeStart: match.index, closeEnd: tags.lastIndex };
    } else if (!match[0].startsWith('<!--')) {
      const info = findOpeningTagEnd(src, match.index);
      if (!info) return null;
      if (!info.selfClosing) depth++;
      tags.lastIndex = info.openEnd;
    }
  }
  return null;
}

function parseModuleSource(src) {
  if (!templateParser) return null;
  for (const sourceType of ['module', 'script']) {
    try {
      return templateParser.parse(src, { ecmaVersion: 'latest', sourceType });
    } catch {
      // Drafts may use either a module or classic script.
    }
  }
  return null;
}

function syntaxAt(ast, offset) {
  const ancestry = [];
  walkScript(ast, node => {
    if (offset < node.start || offset >= node.end) return false;
    ancestry.push(node);
  });
  return ancestry;
}

function declaredRenderFunction(ast) {
  if (!ast) return null;
  const exported = ast.body.filter(node => node.type === 'ExportNamedDeclaration');
  const explicitName = exported.flatMap(node => node.specifiers).find(node => node.exported.name === 'frameSVG')?.local.name;
  const name = explicitName || 'frameSVG';
  const declarations = explicitName ? ast.body : exported.map(node => node.declaration).filter(Boolean);
  for (const declaration of declarations) {
    if (declaration.type === 'FunctionDeclaration' && declaration.id?.name === name) return declaration;
    const initializer = declaration.declarations?.find(node => node.id.name === name)?.init;
    if (declaration.kind === 'const' && /FunctionExpression$/.test(initializer?.type || '')) return initializer;
  }
  return null;
}

// A directly invoked arrow can compose fragments without adding another
// render invocation. Its literal markup still belongs to this render pass.
function inRenderExpression(route,renderer) {
  const index=route.indexOf(renderer);
  if (index<0 || renderer.async || renderer.generator) return false;
  return route.every((n,i)=>i<=index || !/Function(?:Declaration|Expression)$/.test(n.type) ||
    (n.type==='ArrowFunctionExpression' && !n.async && route[i-1].type==='CallExpression' &&
      route[i-1].callee===n && (n.expression || n.body.body.at(-1)?.type==='ReturnStatement' &&
        n.body.body.slice(0,-1).every(s=>s.kind==='const' && s.declarations.every(d=>d.id.type==='Identifier')))));
}

function clockIsStable(fn, clock, declaration = null, lexical = false) {
  let stable = true;
  function hasBinding(pattern) {
    let found = false;
    walkScript(pattern, node => {
      if (node.type === 'Identifier' && node.name === clock) found = true;
    });
    return found;
  }
  walkScript(fn.body, (node,parent) => {
    // At a known lexical read, a sibling's scoped clock cannot change
    // this binding. The call argument is still checked in the outer scope.
    if (lexical && node.type==='ArrowFunctionExpression' && node.params.length===1 &&
        node.params[0].type==='Identifier' && node.params[0].name===clock &&
        parent?.type==='CallExpression' && parent.callee===node) return false;
    if ((node.type === 'VariableDeclarator' && node !== declaration && hasBinding(node.id)) ||
        (node.type === 'CatchClause' && hasBinding(node.param)) ||
        (/Function(?:Declaration|Expression)$/.test(node.type) && (node.id?.name === clock || node.params.some(hasBinding))) ||
        (node.type === 'AssignmentExpression' && hasBinding(node.left)) ||
        (node.type === 'UpdateExpression' && node.argument.name === clock) ||
        (['ForInStatement', 'ForOfStatement'].includes(node.type) && hasBinding(node.left)) ||
        (node.type === 'CallExpression' && node.callee.name === 'eval')) {
      stable = false;
      return false;
    }
  });
  return stable;
}

function literalQuoteAt(src, ast, offset) {
  const leaf = syntaxAt(ast, offset).at(-1);
  if (leaf?.type === 'TemplateElement' && leaf.value.cooked !== null) return '`';
  if (leaf?.type === 'Literal' && typeof leaf.value === 'string') return src[leaf.start];
  return null;
}

function openingTagQuote(file, src, offset) {
  if (!/\.(?:[cm]?js)$/i.test(file)) return null;
  return literalQuoteAt(src, parseModuleSource(src), offset);
}

function encodeMarkup(markup, quote) {
  if (quote === '`') return markup.replace(/[\\`]|\$\{/g, '\\$&');
  if (quote === "'" || quote === '"') {
    const json = JSON.stringify(markup).slice(1, -1);
    return quote === "'" ? json.replace(/\\"/g, '"').replace(/'/g, "\\'") : json;
  }
  return markup;
}

function matchesHint(sourceHint, file, start, end) {
  if (!sourceHint) return true;
  const { file: hintFile, start: from, end: to } = sourceHint;
  return hintFile === file && Number.isSafeInteger(from) && Number.isSafeInteger(to) && from >= 0 &&
    to > from && from < end && start < to;
}

function documentSvgRoots(file, source) {
  const roots = [];
  function visit(node) {
    if (node.tagName?.toLowerCase() === 'svg') {
      const loc = node.sourceCodeLocation;
      if (loc?.endTag) {
        roots.push({ openStart: loc.startTag.startOffset, openEnd: loc.startTag.endOffset,
          closeStart: loc.endTag.startOffset, quote: null, unambiguous: true });
      }
      return;
    }
    for (const child of node.childNodes || []) visit(child);
  }
  try {
    visit(parseMarkup(file, source, () => {}));
  } catch {
    return [];
  }
  return roots;
}

function moduleSvgRoots(src) {
  const ast = parseModuleSource(src);
  if (!ast) return [];
  // Match markup in source coordinates, including quotes escaped for a JS string.
  const markup = src.replace(/\\(?=["'])/g, ' ');
  const tags = /<svg(?=[\s>/])/gi;
  const roots = [];
  for (let match; (match = tags.exec(markup));) {
    const openStart = match.index;
    if (!literalQuoteAt(src, ast, openStart)) continue;
    const info = findOpeningTagEnd(markup, openStart);
    if (!info || info.selfClosing) continue;
    const close = findElementClose(markup, 'svg', info.openEnd, false);
    if (!close) continue;
    const quote = literalQuoteAt(src, ast, close.closeStart);
    if (!quote) continue;
    const path = syntaxAt(ast, openStart);
    const fnIndex = path.findLastIndex(node => /Function(?:Declaration|Expression)$/.test(node.type));
    const owner = path[fnIndex];
    const ret = path[fnIndex + 1]?.type === 'ReturnStatement' ? path[fnIndex + 1]
      : path.slice(fnIndex + 1).find(node => node.type === 'ReturnStatement');
    const expression = ret?.argument || (owner?.expression ? owner.body : null);
    let returnCount = 0;
    if (owner) {
      walkScript(owner.body, node => {
        if (node !== owner.body && /Function(?:Declaration|Expression)$/.test(node.type)) return false;
        if (node.type === 'ReturnStatement') returnCount++;
      });
    }
    const unambiguous = Boolean(expression && returnCount <= 1 && expression.end >= close.closeEnd &&
      path.filter(node => node.start >= expression.start && node.end <= expression.end)
        .every(node => ['Literal', 'TemplateLiteral', 'TemplateElement'].includes(node.type) ||
          (node.type === 'BinaryExpression' && node.operator === '+')));
    tags.lastIndex = close.closeEnd;
    roots.push({ openStart, openEnd: info.openEnd, closeStart: close.closeStart, quote, unambiguous });
  }
  return roots;
}

// Only the entry invocation owns this occurrence of a returned SVG. Leave the
// module that produced it intact, including when it also serves another window.
function returnedScene(files, entry, hint) {
  // Inserting a child targets the final scene, including return branches
  // that refine a local cache. Its read site alone only covers one branch.
  const site=hint.calls.findLast(c=>!c.cached?.local) ?? hint.calls.at(-1);
  const fail={ok:false,previewOnly:true,reason:'无法隔离所选时间范围的根节点调用'};
  if (site.kind!=='call' || !site.direct || site.file!==entry || site.inLoop || hint.memberCount>1) return fail;
  const ast=parseModuleSource(files[entry]);
  const renderer=declaredRenderFunction(ast);
  if (!renderer || site.fnStart!==renderer.start) return fail;
  const route=syntaxAt(ast,site.start);
  let index=route.findIndex(n=>n.start===site.start && n.end===site.end &&
    (site.reference || site.cached ? n.type==='Identifier' && n.name===site.callee :
      n.type==='CallExpression' && n.callee.name===site.callee));
  if (index<0 || !inRenderExpression(route.slice(0,index),renderer)) return fail;
  const source=files[entry];
  const append=node=>node?.type==='CallExpression' &&
    source.slice(node.callee.start,node.callee.end)===appendToScene.toString();
  while (append(route[index-1]) && route[index-1].arguments[0]===route[index]) index--;
  const expression=route[index], parent=route[index-1];
  const location={ok:true,targetFile:entry,indent:'',quote:'`'};
  let out=index;
  while (route[out-1].type==='ConditionalExpression' && route[out-1].test!==route[out]) out--;
  if (route[out-1].type==='ReturnStatement' || route[out-1]===renderer)
    return {...location,outputs:[expression]};

  // Never change a computed constant. The author may consult it before
  // rendering, or apply one last replacement before returning the scene.
  if (parent.type!=='VariableDeclarator' || parent.id.type!=='Identifier' ||
      route[index-2].kind!=='const' || parent.init!==expression) return fail;
  const name=parent.id.name;
  if (!clockIsStable(renderer,name,parent)) return fail;
  const outputs=[];
  const block=route[index-3];
  if (block?.type!=='BlockStatement') return fail;
  walkScript(block,node=>{
    if (/Function(?:Declaration|Expression)$/.test(node.type)) return false;
    if (node.type!=='ReturnStatement' || !node.argument || node.start<parent.end) return;
    let value=node.argument;
    while (append(value)) value=value.arguments[0];
    while (value.type==='CallExpression' && value.callee.type==='MemberExpression' &&
           !value.callee.computed && ['replace','replaceAll','trim'].includes(value.callee.property.name))
      value=value.callee.object;
    if (value.type==='Identifier' && value.name===name) outputs.push(node.argument);
  });
  if (!outputs.length) return fail;
  let shared;
  if (outputs.length>1) {
    let key='__sceneChild';
    while (source.includes(key)) key+='_';
    shared={at:parent.end,key};
  }
  return {...location,outputs,shared};
}

function resolveRootSvgInsertion({ files, entry, file, sourceHint }) {
  if (sourceHint?.origin?.tag==='svg' && sourceHint.calls?.length && /\.m?js$/i.test(entry))
    return returnedScene(files,entry,sourceHint);
  const targetFile = sourceHint?.file || entry || file;
  const src = files[targetFile];
  if (typeof src === 'string') {
    const roots = /\.(?:[cm]?js)$/i.test(targetFile) ? moduleSvgRoots(src) : documentSvgRoots(targetFile, src);
    const matches = roots.filter(root => matchesHint(sourceHint, targetFile, root.openStart, root.openEnd));
    if (matches.length === 1 && (sourceHint || matches[0].unambiguous)) {
      const root = matches[0];
      return { ok: true, targetFile, insertAt: root.closeStart, indent: detectIndent(src, root.closeStart) + '  ',
        quote: root.quote, root };
    }
    if (roots.length) {
      return { ok: false, previewOnly: true, reason: '无法确认当前画面使用的唯一 SVG 根节点，请先定位源码分支' };
    }
  }
  return { ok: false, previewOnly: true, reason: '未在源码中找到可写入的 </svg> 容器' };
}

function resolveInsertionPoint(options) {
  const {entry,files,sourceHint}=options;
  const loc=insertionContainer(options);
  if (!loc.ok || !sourceHint?.window) return loc;
  const ast=parseModuleSource(files[entry]);
  const renderer=declaredRenderFunction(ast);
  const clock=renderer?.params[0];
  const {start,end}=sourceHint.window;
  if (loc.targetFile!==entry || !loc.quote || clock?.type!=='Identifier' || !clockIsStable(renderer,clock.name) ||
      !loc.outputs && !inRenderExpression(syntaxAt(ast,loc.insertAt),renderer))
    return {ok:false,previewOnly:true,reason:'无法确认所选时间范围的入口时钟和插入位置'};
  return {...loc,clock:clock.name,gate:clock.name+' >= '+start+' && '+clock.name+' < '+end};
}

// Emitted in plain JS. Evaluate the source once, do not parse or reserialize
// its children, and use a callback so dollar signs in imported text stay literal.
// Written as ordinary JS in the entry. The existing fragment is evaluated
// once, and the new markup remains its own literal in the caller's scope.
const appendChild=(group,child,active)=>{
  if (!active || !group) return group;
  return group.replace(/<\/g\s*>\s*$|\/>\s*$/,tail=>tail[0]==='/' ? '>'+child+'</g>' : child+tail);
};

const appendToScene=(svg,child)=>{
  if (!child || typeof svg!=='string' || !/^\s*<svg(?=[\s/>])/.test(svg)) return svg;
  return svg.replace(/<\/svg\s*>\s*$/,close=>child+close);
};

function insertionEdits(loc,markup,operand) {
  const {targetFile:file,quote,outputs,shared,gate}=loc;
  const put=(start,after)=>({file,start,end:start,before:'',after});
  const encoded=encodeMarkup(markup,quote);
  if (!gate && !outputs && !operand) return [put(loc.insertAt,encoded)];
  const value=operand??quote+encoded+quote;
  const expression=gate?'('+gate+' ? '+value+' : "")':value;
  if (outputs) {
    const edits=shared ? [put(shared.at,', '+shared.key+' = '+expression)] : [];
    for (const {start,end} of outputs)
      edits.push(put(start,'('+appendToScene.toString()+')(('),put(end,'), '+(shared?.key??expression)+')'));
    return edits;
  }
  const after=quote==='`'?'$'+'{'+expression+'}':quote+' + '+expression+' + '+quote;
  return [put(loc.insertAt,after)];
}

function insertionContainer({ files, entry, file, parentId, sourceHint }) {
  if (sourceHint?.html || sourceHint?.origin?.html) unbound('不能在 HTML 元素中直接插入 SVG 图元');
  if (!parentId) return resolveRootSvgInsertion({ files, entry, file, sourceHint });
  const found = resolveElementSpan(files, parentId, sourceHint);
  if (!found.ok) return found;
  const { file: targetFile, openStart, closeStart, selfClosing } = found.span;
  if (/\.html?$/i.test(targetFile)) {
    const doc=parseMarkup(targetFile,files[targetFile],()=>{});
    function svgContainer(node) {
      if (node.sourceCodeLocation?.startTag?.startOffset===openStart)
        return node.namespaceURI==='http://www.w3.org/2000/svg' && ['svg','g','a','symbol','defs','switch'].includes(node.tagName);
      return node.childNodes?.some(svgContainer);
    }
    if (!svgContainer(doc)) unbound('未确认该 HTML 文档中目标的 SVG 容器身份');
  }
  if (selfClosing) {
    return { ok: false, previewOnly: true, reason: `父容器 ${parentId} 为自闭合元素，不能直接插入子图层` };
  }
  const src = files[targetFile];
  const quote = openingTagQuote(targetFile, src, closeStart);
  if (/\.(?:[cm]?js)$/i.test(targetFile) && !quote) {
    return { ok: false, previewOnly: true, reason: '无法确定父容器的 JavaScript 字符串位置' };
  }
  return { ok: true, targetFile, insertAt: closeStart, indent: detectIndent(src, openStart) + '  ', quote };
}

function findStaticElementSpansInFile(file, src, layerId) {
  if (!src.includes(layerId)) return [];
  const tags = /<!--[\s\S]*?-->|<([a-zA-Z][\w:-]*)(?=[\s>/])/g;
  const matches = [];
  let m;
  while ((m = tags.exec(src))) {
    const tag = m[1];
    if (!tag) continue;
    const openStart = m.index;
    const openInfo = findOpeningTagEnd(src, openStart);
    if (!openInfo) continue;
    tags.lastIndex = openInfo.openEnd;
    const openTag = src.slice(openStart, openInfo.openEnd);
    if (!openTag.includes(layerId) || !readOpeningTagAttributes(openTag).some(attr =>
      ['id', 'data-layer', 'data-group', 'data-motif-id'].includes(attr.name)
      && openTag.slice(attr.valueStart, attr.valueEnd) === layerId
    )) continue;
    const closeInfo = findElementClose(src, tag, openInfo.openEnd, openInfo.selfClosing);
    if (!closeInfo) continue;
    matches.push({
      file,
      tag,
      openStart,
      openEnd: openInfo.openEnd,
      closeStart: closeInfo.closeStart,
      closeEnd: closeInfo.closeEnd,
      selfClosing: openInfo.selfClosing,
      raw: src.slice(openStart, closeInfo.closeEnd)
    });
  }
  return matches;
}

function resolveElementSpan(files, layerId, sourceHint) {
  if (sourceHint?.kind === 'tag') {
    const {file,start:openStart} = sourceHint;
    const src = files[file];
    const tag = src?.slice(openStart).match(/^<([\w:-]+)(?=[\s/>])/)?.[1];
    const opening = tag && findOpeningTagEnd(src,openStart);
    const closing = opening && findElementClose(src,tag,opening.openEnd,opening.selfClosing);
    if (!closing || opening.openEnd !== sourceHint.end || (sourceHint.tag && tag.toLowerCase() !== (sourceHint.baseTag??sourceHint.tag).toLowerCase()))
      return {ok:false,previewOnly:true,reason:'来源标签已变化'};
    return {ok:true,span:{file,tag,openStart,...opening,...closing,raw:src.slice(openStart,closing.closeEnd)}};
  }
  // Source-only commands can locate a named declaration when no live frame is attached.
  if (!layerId || sourceHint?.kind) return {ok:false,previewOnly:true,reason:'没有可验证的元素范围'};
  const hits = [];
  for (const [file, src] of Object.entries(files || {})) {
    if (typeof src !== 'string') continue;
    if (sourceHint && sourceHint.file !== file) continue;
    hits.push(...findStaticElementSpansInFile(file, src, layerId)
      .filter(span => matchesHint(sourceHint, file, span.openStart, span.openEnd)));
  }
  if (hits.length === 0) {
    return { ok: false, previewOnly: true, reason: `图层 ${layerId} 缺少可验证的元素范围` };
  }
  if (hits.length > 1) {
    return { ok: false, previewOnly: true, reason: `图层 ${layerId} 在源码中命中 ${hits.length} 处重复定义，拒绝歧义写回` };
  }
  return { ok: true, span: hits[0] };
}

function detectIndent(src, offset) {
  const lineStart = src.lastIndexOf('\n', offset) + 1;
  const prefix = src.slice(lineStart, offset);
  const m = prefix.match(/^[ \t]*/);
  return m ? m[0] : '  ';
}

function expandLineDeletion(src, start, end) {
  let s = start;
  let e = end;
  const lineStart = src.lastIndexOf('\n', s - 1) + 1;
  if (/^[ \t]*$/.test(src.slice(lineStart, s))) {
    s = lineStart;
    if (src[e] === '\r' && src[e + 1] === '\n') e += 2;
    else if (src[e] === '\n') e += 1;
  }
  return { start: s, end: e };
}

function readOpeningTagAttributes(openTag) {
  const attrs = [];
  const tokens = /(\s+)([a-zA-Z_:][\w:.-]*)(?:\s*(=)\s*)?|\$\{|["']/g;
  let match;
  while ((match = tokens.exec(openTag))) {
    if (match[0] === '${') {
      const expr = extractTemplateExpr(openTag, match.index);
      if (!expr) break;
      tokens.lastIndex = expr.innerEnd + 1;
      continue;
    }
    // Source ranges are UTF-16 offsets in the raw file. Exclude JS escape
    // slashes from the attribute value, but retain them in the edit span.
    const escaped=match[3] && openTag[tokens.lastIndex]==='\\' && /["']/.test(openTag[tokens.lastIndex+1]);
    if (escaped) tokens.lastIndex++;
    const next = openTag[tokens.lastIndex];
    const quote = match[2] ? (match[3] && (next === '"' || next === "'") ? next : null) : match[0];
    let valueStart = null;
    let valueEnd = null;
    if (quote) {
      const quoteStart = tokens.lastIndex + (match[2] ? 0 : -1);
      valueStart = quoteStart + 1;
      valueEnd = findQuoteEnd(openTag, quoteStart, true, true);
      if (valueEnd < 0) break;
      tokens.lastIndex = valueEnd + 1;
      if (escaped && openTag[valueEnd-1]==='\\') valueEnd--;
    } else if (match[3]) {
      valueStart = tokens.lastIndex;
      valueEnd = valueStart;
      while (valueEnd < openTag.length && !/[\s>]/.test(openTag[valueEnd]) && !openTag.startsWith('/>', valueEnd)) {
        if (openTag.startsWith('${', valueEnd)) {
          const expr = extractTemplateExpr(openTag, valueEnd);
          if (!expr) break;
          valueEnd = expr.innerEnd + 1;
        } else {
          valueEnd++;
        }
      }
      if (valueEnd === valueStart) break;
      tokens.lastIndex = valueEnd;
    }
    if (match[2]) attrs.push({ name: match[2], start: match.index, nameStart: match.index + match[1].length,
      end: tokens.lastIndex, valueStart, valueEnd, quote });
  }
  return attrs;
}

function escapeTemplateAttribute(value) {
  let cursor = 0;
  let escaped = '';
  for (let i = 0; i < value.length; i++) {
    if (value[i] === '\\') { i++; continue; }
    if (!value.startsWith('${', i)) continue;
    const expr = extractTemplateExpr(value, i);
    if (!expr) continue;
    escaped += escapeAttr(value.slice(cursor, i)) + value.slice(i, expr.innerEnd + 1);
    cursor = expr.innerEnd + 1;
    i = expr.innerEnd;
  }
  return escaped + escapeAttr(value.slice(cursor));
}

function upsertAttributeInOpeningTag(openTag, attrName, attrValue, opts = {}) {
  const attr = readOpeningTagAttributes(openTag).find(item => item.name === attrName);
  if (attrValue === null || attrValue === undefined || attrValue === '') {
    return attr ? openTag.slice(0, attr.start) + openTag.slice(attr.end) : openTag;
  }
  const value = opts.raw === true ? escapeTemplateAttribute(String(attrValue)) : escapeAttr(attrValue);
  const markup = `${attrName}="${value}"`;
  const formatted = opts.raw ? markup : encodeMarkup(markup, opts.quote);
  if (attr) {
    return openTag.slice(0, attr.nameStart) + formatted + openTag.slice(attr.end);
  }
  if (openTag.endsWith('/>')) {
    return openTag.slice(0, -2) + ' ' + formatted + '/>';
  }
  return openTag.slice(0, -1) + ' ' + formatted + '>';
}

function readAttrRawValue(openTag, attrName) {
  const attr = readOpeningTagAttributes(openTag).find(item => item.name.toLowerCase() === attrName);
  return attr ? openTag.slice(attr.valueStart, attr.valueEnd) : null;
}

function hasDynamicExpression(value) {
  return typeof value === 'string' && (value.includes('${') || /\bvar\s*\(/i.test(value));
}

function dynamicPropertyGuard(openTag, attribute) {
  const style = readAttrRawValue(openTag, 'style');
  const inlineValue = style?.match(new RegExp(`(?:^|;)\\s*${escapeRegExp(attribute)}\\s*:\\s*([^;]*)`, 'i'))?.[1];
  if (hasDynamicExpression(readAttrRawValue(openTag, attribute)) || hasDynamicExpression(inlineValue) ||
      (style?.includes('${') && (attribute === 'style' || inlineValue === undefined))) {
    return { ok: false, previewOnly: true, reason: `属性 ${attribute} 由动态表达式驱动，禁止覆盖为静态值` };
  }
  return null;
}

// The parent matrix maps local SVG units to the current root's user space.
function defaultLayerGeometry(tag, box, matrix) {
  if (!Array.isArray(matrix) || matrix.length !== 6 || !matrix.every(Number.isFinite)) return null;
  const [a,b,c,d,e,f] = matrix;
  const det = a*d - b*c;
  if (!Number.isFinite(det) || !det) return null;
  if (!box || ![box.x,box.y,box.w,box.h].every(Number.isFinite) || box.w <= 0 || box.h <= 0) return null;
  const dx = box.x + box.w/2 - e;
  const dy = box.y + box.h/2 - f;
  const cx = (d*dx - c*dy)/det;
  const cy = (a*dy - b*dx)/det;
  // Fit the transformed half-extents, including reflection, rotation and skew.
  const ratio = tag === 'rect' ? 2 : 1;
  const r = 0.12 * Math.min(box.w/(ratio*Math.abs(a) + Math.abs(c)), box.h/(ratio*Math.abs(b) + Math.abs(d)));
  if (![cx,cy,r,4*r,cx-2*r,cy-r].every(Number.isFinite) || r <= 0) return null;
  return tag === 'rect' ? {x: cx-2*r, y: cy-r, width: 4*r, height: 2*r, rx: r/5} : {cx,cy,r};
}

function buildLayerMarkup({ files, parentId, layerId, label, tag = 'rect', attributes = {},
                            viewBox, parentWorldMatrix },loc) {
  const safeId = String(layerId || `layer-${Date.now()}`).replace(/[^a-zA-Z0-9_-]/g, '-');
  const safeTag = ['rect', 'circle', 'ellipse', 'line', 'path', 'text', 'g'].includes(tag) ? tag : 'rect';
  const isGroup = safeTag === 'g';
  const {targetFile,indent}=loc;

  const defaults = { id: safeId, ...(label && label !== safeId ? { 'data-label': label } : {}) };
  if (safeTag === 'rect' || safeTag === 'circle') {
    // Source-only callers may not have a runtime viewport.
    if (viewBox === undefined && loc.root) {
      const raw = readAttrRawValue(files[targetFile].slice(loc.root.openStart,loc.root.openEnd), 'viewbox');
      const values = raw?.trim().split(/[\s,]+/).map(Number);
      if (values?.length === 4 && values.every(Number.isFinite)) {
        const [x,y,w,h] = values;
        viewBox = {x,y,w,h};
      }
    }
    const matrix = parentId ? parentWorldMatrix : parentWorldMatrix ?? [1,0,0,1,0,0];
    const geometry = viewBox === undefined && parentWorldMatrix === undefined
      ? safeTag === 'rect' ? {x:'38%',y:'44%',width:'24%',height:'12%',rx:'1%'} : {cx:'50%',cy:'50%',r:'10%'}
      : defaultLayerGeometry(safeTag, viewBox, matrix);
    if (!geometry) return {ok:false, previewOnly:false, reason:'无法确认有效视口或可逆的父级变换，未创建图层'};
    Object.assign(defaults, geometry, {fill:'#7966E9', opacity:'0.85'});
  }
  const merged = { ...defaults, ...attributes };
  const attrStr = Object.entries(merged)
    .filter(([, v]) => v !== undefined && v !== null && v !== '')
    .map(([k, v]) => `${k}="${escapeAttr(v)}"`)
    .join(' ');
  const markup = isGroup ? `${indent}<g ${attrStr}>\n${indent}</g>\n` : `${indent}<${safeTag} ${attrStr}/>\n`;
  return {ok:true,markup,layerId:safeId};
}

function planCreateLayer(options) {
  const loc = resolveInsertionPoint(options);
  if (!loc.ok) return loc;
  const built=buildLayerMarkup(options,loc);
  if (!built.ok) return built;
  return {ok:true,edits:insertionEdits(loc,built.markup)};
}

function unbound(reason) {
  throw Object.assign(Error(reason), {code:'UNBOUND_STRUCTURE'});
}

function literalAt(ast, offset) {
  const path = syntaxAt(ast,offset);
  if (path.some(n=>n.type==='TaggedTemplateExpression')) return null;
  const leaf = path.at(-1);
  if (leaf?.type==='Literal' && typeof leaf.value==='string') return leaf;
  if (leaf?.type==='TemplateLiteral') return leaf; // A complete interpolation starts or ends here.
  return leaf?.type==='TemplateElement' ? path.at(-2) : null;
}

// A tag nested in a conditional string cannot be moved into a different template.
// Transport the entire interpolation only when it yields this one element or nothing.
function movementUnits(src, ast, spans) {
  if (!ast || spans.length<2) return spans;
  const owners = spans.map(sp=>literalAt(ast,sp.openStart));
  if (owners.every(n=>n===owners[0])) return spans;
  return spans.map((sp,i)=>{
    const literal=owners[i];
    if (!literal || src.slice(literal.start+1,sp.openStart).trim() ||
        src.slice(sp.closeEnd,literal.end-1).trim()) return sp;
    const path=syntaxAt(ast,sp.openStart);
    const index=path.indexOf(literal);
    const condition=path[index-1], outer=path[index-2];
    if (condition?.type!=='ConditionalExpression' || outer?.type!=='TemplateLiteral') return sp;
    const other=condition.consequent===literal ? condition.alternate :
      condition.alternate===literal ? condition.consequent : null;
    if (other?.value!=='' && !(other?.type==='TemplateLiteral' && !other.expressions.length &&
        other.quasis[0].value.cooked==='')) return sp;
    const slot=outer.expressions.indexOf(condition);
    if (slot<0) return sp;
    const openStart=outer.quasis[slot].end, closeEnd=outer.quasis[slot+1].start;
    return {...sp,openStart,closeEnd,raw:src.slice(openStart,closeEnd)};
  });
}

// Ranges must stay inside a single JS string. A movement across render branches
// must never exchange only the markup below their respective conditionals.
function scopeStructure({files,sourceHints}, spans, edits) {
  const file=spans[0]?.file, src=files[file];
  if (!file || !spans.every(sp=>sp.file===file) || edits.some(edit=>edit.file!==file))
    unbound('不能跨文件移动结构片段');
  const hints=Object.values(sourceHints ?? {});
  const window=hints.find(h=>h?.window)?.window;
  if (!/\.[cm]?js$/i.test(file)) {
    if (window) unbound('无法确认文档的局部时钟');
    return edits;
  }
  const ast=parseModuleSource(src);
  const owner=literalAt(ast,spans[0].openStart);
  if (!owner || spans.some(sp=>literalAt(ast,sp.openStart)!==owner || literalAt(ast,sp.closeEnd-1)!==owner) ||
      edits.some(edit=>edit.start<=owner.start || edit.end>=owner.end))
    unbound('无法在同一模板作用域内隔离结构修改');
  if (!window) return edits;
  const {start,end}=window;
  if (!Number.isFinite(start) || !Number.isFinite(end) || start>=end ||
      hints.some(h=>h?.window?.start!==start || h?.window?.end!==end))
    unbound('所选对象的时间范围不一致');
  const renderer=declaredRenderFunction(ast);
  const clock=renderer?.params[0];
  if (clock?.type!=='Identifier' || !inRenderExpression(syntaxAt(ast,owner.start),renderer) ||
      !clockIsStable(renderer,clock.name)) unbound('无法确认所选时间范围的入口时间');
  const q=src[owner.start];
  const test=clock.name+' >= '+start+' && '+clock.name+' < '+end;
  // Keep the changed siblings together so a subsequent edit can bind their own branch.
  const ordered=[...edits].sort((a,b)=>a.start-b.start);
  const from=ordered[0].start, to=ordered.at(-1).end;
  let cursor=from, changed='';
  for (const edit of ordered) {
    if (cursor>edit.start || src.slice(edit.start,edit.end)!==edit.before)
      unbound('结构片段重叠或已失效');
    changed+=src.slice(cursor,edit.start)+edit.after;
    cursor=edit.end;
  }
  const before=src.slice(from,to);
  const branch='('+test+' ? '+q+changed+q+' : '+q+before+q+')';
  const after=q==='`' ? '$'+'{'+branch+'}' : q+' + '+branch+' + '+q;
  return [{file,start:from,end:to,before,after}];
}

function planDeleteLayers({ files, sourceHints, layerIds }) {
  const spans = [];
  for (const id of layerIds || []) {
    const found = resolveElementSpan(files, id, sourceHints?.[id]);
    if (!found.ok) return found;
    spans.push(found.span);
  }
  if (!spans.length) return { ok: false, previewOnly: true, reason: '未选择图层' };
  // Deduplicate nested spans (equivalent to PhotoCraft LayerIndex::roots)
  const roots = spans.filter(a => !spans.some(b => b !== a && b.file === a.file && b.openStart <= a.openStart && b.closeEnd >= a.closeEnd));
  const issue=deletionIssue(files,roots);
  if (issue) return {ok:false,reason:issue};
  const edits = roots.flatMap(sp => {
    const range = expandLineDeletion(files[sp.file], sp.openStart, sp.closeEnd);
    return scopeStructure({files,sourceHints}, [sp], [
      {file:sp.file, ...range, before:files[sp.file].slice(range.start,range.end), after:''}
    ]);
  });
  return { ok: true, edits };
}

// Parse just the selected SVG, retaining source offsets. Never replace text in
// author metadata, comments, or unrelated JS that happens to look like markup.
function structureFragment(span) {
  const prefix='<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">';
  const doc=parseMarkup('fragment.svg',prefix+span.raw+'</svg>',()=>unbound('无法确认所选 SVG 片段的结构'));
  const roots=doc.childNodes[0].childNodes;
  if (roots.length!==1) unbound('所选片段不是单一 SVG 节点');
  function read(node) {
    const loc=node.sourceCodeLocation.startTag;
    const start=loc.startOffset-prefix.length, end=loc.endOffset-prefix.length;
    const open=span.raw.slice(start,end);
    const attrs=readOpeningTagAttributes(open);
    if (attrs.length!==node.attrs.length) unbound('存在无法定位的动态属性');
    return {tag:node.tagName,start,end,close:node.sourceCodeLocation.endOffset-prefix.length,open,attrs,children:node.childNodes.map(read)};
  }
  return read(roots[0]);
}

const idReferences=/^aria-(?:labelledby|describedby|controls|owns|flowto|activedescendant|details|errormessage)$/;
const urlReferences=/^(?:style|fill|stroke|filter|mask|clip-path|cursor|marker(?:-start|-mid|-end)?)$/;
function copyReference(name,raw,ids) {
  if (!ids.size) return raw;
  const mapped=id=>ids.get(id) ?? id;
  if (name==='id') return mapped(raw);
  if (!idReferences.test(name) && !urlReferences.test(name) &&
      !['href','xlink:href','begin','end'].includes(name)) return raw;
  if (/\$\{|\\|&#|&(?:quot|apos);/.test(raw)) unbound('动态或转义引用无法安全重定向');
  if (idReferences.test(name)) return raw.replace(/\S+/g,mapped);
  if (name==='begin' || name==='end')
    return raw.replace(/(^|;)(\s*)([^;\s]+)(?=\.[a-zA-Z])/g,(_,sep,gap,id)=>sep+gap+mapped(id));
  if (name==='href' || name==='xlink:href')
    return raw.replace(/^(\s*)#([^\s]+)(\s*)$/,(_,left,id,right)=>left+'#'+mapped(id)+right);
  return raw.replace(/(url\(\s*(["']?)#)([^\s)"']+)(\2\s*\))/gi,(_,left,q,id,right)=>left+mapped(id)+right);
}

// A duplicated template must not run a producer or mutate project state a second time.
function checkCopyExpressions(span,edits,source) {
  if (!/\.[cm]?js$/i.test(span.file) || !span.raw.includes('${')) return;
  const ast=parseModuleSource(source);
  const literal=ast && literalAt(ast,span.openStart);
  if (literal?.type!=='TemplateLiteral') unbound('无法确认复制片段的模板表达式');
  for (const expr of literal.expressions) {
    if (expr.start<span.openStart || expr.start>=span.closeEnd) continue;
    if (!edits.some(a=>span.openStart+a.start<=expr.start && span.openStart+a.end>=expr.end))
      unbound('无法确认动态子树中的标识与引用');
    walkScript(expr,n=>{
      if (!['Identifier','Literal','BinaryExpression','ConditionalExpression','LogicalExpression','UnaryExpression'].includes(n.type)
          || n.operator==='delete') unbound('复制会重复执行无法证明无副作用的表达式');
    });
  }
}

function copySnippets(roots,files) {
  const ids=new Map(), used=new Set(), animationTargets=[];
  const sources=Object.values(files);
  const entries=roots.map(span=>{
    const edits=[];
    function visit(node) {
      if (/^(script|style|foreignObject)$/i.test(node.tag)) unbound('所选副本包含脚本、样式表或外部文档');
      for (const attr of node.attrs) {
        const {name,valueStart,valueEnd}=attr;
        const raw=node.open.slice(valueStart,valueEnd);
        if (/^(animate(?:Transform|Motion|Color)?|set)$/i.test(node.tag) && /^(?:xlink:)?href$/.test(name))
          animationTargets.push(raw.trim());
        if (/^on/i.test(name) || (/^(xlink:)?href$/.test(name) && /^\s*javascript:/i.test(raw)))
          unbound('所选副本包含活动事件');
        if (name==='id') {
          if (!raw || /[&\s\\]|\$\{/.test(raw) || ids.has(raw)) unbound('无法唯一重定向动态或重复 ID');
          let id=raw+'-copy', n=1;
          while (used.has(id) || sources.some(src=>src.includes(id))) id=raw+'-copy-'+(++n);
          ids.set(raw,id);
          used.add(id);
        }
        edits.push({name,raw,start:node.start+valueStart,end:node.start+valueEnd});
      }
      node.children.forEach(visit);
    }
    visit(structureFragment(span));
    checkCopyExpressions(span,edits,files[span.file]);
    return {span,edits};
  });
  if (animationTargets.some(ref=>!ref.startsWith('#') || !ids.has(ref.slice(1))))
    unbound('副本中的动画会继续驱动选区外的对象');
  if (ids.size) {
    for (const [file,source] of Object.entries(files)) {
      const sheets=/\.css$/i.test(file) ? [source] : Array.from(source.matchAll(/<style\b[^>]*>([\s\S]*?)<\/style>/gi),m=>m[1]);
      for (const sheet of sheets) {
        for (const [,name] of sheet.matchAll(/#([\w-]+)/g))
          if (ids.has(name)) unbound('样式表引用了待复制的 ID，无法独立隔离样式');
      }
    }
  }
  // Resolve after collecting all IDs so forward and cross-selection references work.
  return entries.map(({span,edits})=>{
    let clone=span.raw;
    for (const {name,raw,start,end} of edits.reverse()) {
      const replacement=copyReference(name,raw,ids);
      if (replacement!==raw) clone=clone.slice(0,start)+replacement+clone.slice(end);
    }
    return clone;
  });
}

function planDuplicateLayers({ files, sourceHints, layerIds }) {
  const spans = [];
  for (const id of layerIds || []) {
    const found = resolveElementSpan(files, id, sourceHints?.[id]);
    if (!found.ok) return found;
    spans.push(found.span);
  }
  if (!spans.length) return { ok: false, previewOnly: true, reason: '未选择图层' };
  const roots = spans.filter(a => !spans.some(b => b !== a && b.file === a.file && b.openStart <= a.openStart && b.closeEnd >= a.closeEnd));
  const clones = copySnippets(roots,files);
  const edits = roots.flatMap((sp,index) => {
    const src = files[sp.file];
    const indent = detectIndent(src, sp.openStart);
    const cloned = clones[index];
    const space = encodeMarkup('\n'+indent, openingTagQuote(sp.file, src, sp.openStart));
    return scopeStructure({files,sourceHints}, [sp], [
      {file:sp.file,start:sp.closeEnd,end:sp.closeEnd,before:'',after:space+cloned}
    ]);
  });
  return { ok: true, edits };
}

function planGroupLayers({ files, sourceHints, layerIds, groupId, groupLabel }) {
  const spans = [];
  for (const id of layerIds || []) {
    const found = resolveElementSpan(files, id, sourceHints?.[id]);
    if (!found.ok) return found;
    spans.push(found.span);
  }
  if (!spans.length) return { ok: false, previewOnly: true, reason: '请至少选择一个图层进行编组' };
  let roots = spans
    .filter(a => !spans.some(b => b !== a && b.file === a.file && b.openStart <= a.openStart && b.closeEnd >= a.closeEnd))
    .sort((a, b) => a.openStart - b.openStart);
  const file = roots[0].file;
  if (!roots.every(r => r.file === file)) {
    return { ok: false, previewOnly: true, reason: '跨文件图层不能直接合并为同一个源码编组' };
  }
  const src = files[file];
  if (new Set(roots.map(sp=>enclosingContainer(src,sp)?.openEnd)).size>1)
    unbound('不同父容器的坐标系和继承属性无法直接合并');
  if (/\.[cm]?js$/i.test(file)) roots = movementUnits(src, parseModuleSource(src), roots);
  const quote = openingTagQuote(file, src, roots[0].openStart) ?? (/\.[cm]?js$/i.test(file) ? '`' : null);
  const safeGid = String(groupId || `group-${Date.now()}`).replace(/[^a-zA-Z0-9_-]/g, '-');
  const labelAttr = groupLabel ? ` data-label="${escapeAttr(groupLabel)}"` : '';
  const topmost = roots[roots.length - 1];
  const indent = detectIndent(src, topmost.openStart);
  const line = encodeMarkup('\n'+indent, quote);
  const wrapped = encodeMarkup(`<g id="${safeGid}"${labelAttr}>`, quote)
    + roots.map(r=>line+'  '+r.raw).join('') + line + '</g>';

  const edits = [];
  for (let i = 0; i < roots.length - 1; i++) {
    const del = expandLineDeletion(src, roots[i].openStart, roots[i].closeEnd);
    edits.push({ file, start: del.start, end: del.end, before: src.slice(del.start, del.end), after: '' });
  }
  edits.push({ file, start: topmost.openStart, end: topmost.closeEnd, before: topmost.raw, after: wrapped });
  return { ok: true, edits:scopeStructure({files,sourceHints}, roots, edits) };
}

const inheritedPaint=new Set([
  'fill','fill-opacity','fill-rule','stroke','stroke-width','stroke-opacity','stroke-linecap','stroke-linejoin',
  'stroke-miterlimit','stroke-dasharray','stroke-dashoffset','color','visibility','pointer-events','paint-order',
  'clip-rule','font-size','font-family','font-style','font-weight','text-anchor'
]);

function ungroupEdits(span,files) {
  const {file,openStart,openEnd,closeStart,closeEnd}=span;
  const source=files[file];
  const group=source.slice(openStart,openEnd);
  if (group.includes('${') || /\\["']/.test(group))
    unbound('动态或转义的组属性无法安全拆分');
  const inherited=new Map();
  function inherit(name,value) {
    if (name==='opacity' && value==='1') return;
    if (!inheritedPaint.has(name) || /\$\{|\\|&|\b(?:inherit|unset|revert|var\(|calc\()/i.test(value))
      unbound('无法将编组的合成、样式或动态继承等价转移到子节点');
    inherited.set(name,value);
  }
  let transform='', style='';
  for (const attr of readOpeningTagAttributes(group)) {
    const name=attr.name, value=group.slice(attr.valueStart,attr.valueEnd);
    if (name==='id') {
      const key=escapeRegExp(value);
      const hash=new RegExp('#'+key+'(?![\\w-])');
      const lookup=new RegExp(`getElementById\\(\\s*["']${key}["']`);
      const link=new RegExp(`(?:aria-(?:labelledby|describedby|controls|owns|flowto|activedescendant|details|errormessage)|begin|end)\\s*=\\s*["'][^"']*\\b${key}(?:\\.|[\\s"'])`);
      if (value.includes('${') || Object.values(files).some(src=>hash.test(src) || lookup.test(src) || link.test(src)))
        unbound('编组身份存在引用，解组将破坏引用目标');
    } else if (name==='style') style=value;
    else if (name==='transform') transform=value.trim();
    else if (name!=='aria-label' && !name.startsWith('data-')) inherit(name,value);
  }
  if (style) {
    let declarations;
    try { declarations=parseCSS(style,{from:undefined}).nodes; }
    catch { unbound('无法解析编组的内联样式'); }
    for (const d of declarations) {
      if (d.type==='comment') continue;
      if (d.type!=='decl' || d.important) unbound('无法确认编组的样式优先级');
      inherit(d.prop,d.value);
    }
  }
  const edit=(start,end,after)=>({file,start,end,before:source.slice(start,end),after});
  if (!transform && !inherited.size) {
    const inner=source.slice(openEnd,closeStart).replace(/^\r?\n/,'').replace(/\r?\n[ \t]*$/,'');
    if (/<(?:animate\w*|set|style|script|title|desc)\b/i.test(inner) &&
        structureFragment(span).children.some(child=>/^(?:animate.*|set|style|script|title|desc)$/i.test(child.tag)))
      unbound('解组会更改组动画、脚本或描述信息的作用对象');
    return [edit(openStart,closeEnd,inner)];
  }
  if (transform && !/^(?:\s*(?:matrix|translate|scale|rotate|skewX|skewY)\([\d+.,eE\s-]+\)\s*,?)+$/.test(transform))
    unbound('组变换不是可安全合并的静态 SVG 变换');
  const quote=openingTagQuote(file,source,openStart);
  const children=structureFragment(span).children;
  const edits=[edit(openStart,openEnd,''),edit(closeStart,closeEnd,'')];
  let cursor=openEnd;
  for (const child of children) {
    const start=openStart+child.start, end=openStart+child.end;
    if (/^(?:defs|script|style|animate.*|set|title|desc|metadata|foreignObject)$/i.test(child.tag) ||
        source.slice(cursor,start).includes('${')) unbound('编组包含独立定义、动画或动态子节点');
    cursor=openStart+child.close;
    let next=child.open;
    const attrs=new Map(child.attrs.map(a=>[a.name,child.open.slice(a.valueStart,a.valueEnd)]));
    if (/\b(?:inherit|unset)\b/i.test(attrs.get('style') ?? '') && inherited.size)
      unbound('子节点的内联继承需要保留编组');
    if (transform) {
      if (/\btransform(?:-origin|-box)?\s*:/i.test(attrs.get('style') || '') || attrs.has('transform-origin') ||
          child.children.some(n=>/^animate(?:Transform|Motion)$/i.test(n.tag) || /attributeName\s*=\s*['"]transform['"]/.test(n.open)))
        unbound('子节点变换由样式或动画控制');
      const local=attrs.get('transform');
      if (local && /[&\\]|\$\{|^\s*(?:inherit|var\(|none)/i.test(local)) unbound('子节点变换无法静态合并');
      next=upsertAttributeInOpeningTag(next,'transform',local ? transform+' '+local : transform,{quote});
    }
    for (const [name,value] of inherited) {
      if (attrs.has(name) && attrs.get(name)!=='inherit') continue;
      next=upsertAttributeInOpeningTag(next,name,value,{quote});
    }
    if (next!==child.open) edits.push(edit(start,end,next));
  }
  if (source.slice(cursor,closeStart).includes('${')) unbound('存在动态生成的子节点');
  return edits;
}

function planUngroupLayer({ files, sourceHints, groupId }) {
  const found = resolveElementSpan(files, groupId, sourceHints?.[groupId]);
  if (!found.ok) return found;
  const sp = found.span;
  if (sp.tag.toLowerCase() !== 'g' || sp.selfClosing) {
    return { ok: false, previewOnly: true, reason: `${groupId} 不是可解组的 <g> 容器` };
  }
  return {ok:true,edits:scopeStructure({files,sourceHints}, [sp], ungroupEdits(sp,files))};
}

function enclosingContainer(src,sp) {
  // Find enclosing container by scanning backwards for unmatched <g> or <svg>
  const before = src.slice(0, sp.openStart);
  let container;
  const tokenRe = /<(\/)?(svg|g)(?=[\s>/])/gi;
  let tm;
  while ((tm = tokenRe.exec(before)) !== null) {
    const isClose = Boolean(tm[1]);
    const tName = tm[2].toLowerCase();
    if (!isClose) {
      const info = findOpeningTagEnd(src, tm.index);
      if (info && !info.selfClosing) {
        const closeInfo = findElementClose(src, tName, info.openEnd, false);
        if (closeInfo && closeInfo.closeStart >= sp.closeEnd) {
          container = { openEnd: info.openEnd, closeStart: closeInfo.closeStart };
        }
      }
    }
  }
  return container;
}

function findSiblingSpans(src, parentStart, parentEnd, ast) {
  const siblings = [];
  let i = parentStart;
  while (i < parentEnd) {
    const lt = src.indexOf('<', i);
    if (lt < 0 || lt >= parentEnd) break;
    if (ast && !literalAt(ast,lt)) { i=lt+1; continue; }
    if (src.startsWith('<!--', lt)) {
      const endComment = src.indexOf('-->', lt + 4);
      i = endComment < 0 ? parentEnd : endComment + 3;
      continue;
    }
    if (src[lt + 1] === '/' || src[lt + 1] === '!' || src[lt + 1] === '?') {
      const gt = src.indexOf('>', lt + 2);
      i = gt < 0 ? parentEnd : gt + 1;
      continue;
    }
    const tagMatch = src.slice(lt).match(/^<([a-zA-Z][\w:-]*)(?=[\s>/])/);
    if (!tagMatch) { i = lt + 1; continue; }
    const tag = tagMatch[1];
    const openInfo = findOpeningTagEnd(src, lt);
    if (!openInfo || openInfo.openEnd > parentEnd) break;
    const closeInfo = findElementClose(src, tag, openInfo.openEnd, openInfo.selfClosing);
    if (!closeInfo || closeInfo.closeEnd > parentEnd) break;
    siblings.push({ tag, openStart: lt, openEnd: openInfo.openEnd, closeStart: closeInfo.closeStart, closeEnd: closeInfo.closeEnd, raw: src.slice(lt, closeInfo.closeEnd) });
    i = closeInfo.closeEnd;
  }
  return siblings;
}

function verifyEvaluationOrder(files,file,start,end) {
  if (!/\.[cm]?js$/i.test(file)) return;
  const mod=sourceIndex(files).moduleFor(file);
  if (!mod) unbound('无法验证求值顺序');
  walkScript(mod.ast,n=>{
    if (n.start>=end || n.end<=start) return false;
    if (n.start<start || n.end>end) return;
    if (n.type==='MemberExpression' && n.object.name==='Math' && !mod.lookup(n.object)) return false;
    if (n.type==='CallExpression' && n.callee.type==='MemberExpression' &&
        n.callee.object.name==='Math' && !mod.lookup(n.callee.object) &&
        /^(sin|cos|tan|floor|round|abs|max|min|sqrt|ceil|pow|hypot)$/.test(fieldName(n.callee))) return;
    if (['AssignmentExpression','AwaitExpression','CallExpression','MemberExpression','NewExpression',
         'TaggedTemplateExpression','UpdateExpression','YieldExpression'].includes(n.type) || n.operator==='delete')
      unbound('交换这些片段会改变调用或表达式的求值顺序');
  });
}

function planReorderLayer({ files, sourceHints, liveHints, layerId, direction, targetParentId, targetIndex }) {
  const found = resolveElementSpan(files, layerId, sourceHints?.[layerId]);
  if (!found.ok) return found;
  const sp = found.span;
  const src = files[sp.file];

  // Move into a target group
  if (targetParentId) {
    const target = resolveElementSpan(files, targetParentId, sourceHints?.[targetParentId]);
    if (!target.ok) return target;
    if (target.span.file !== sp.file || target.span.selfClosing) {
      return { ok: false, previewOnly: true, reason: '目标父编组不可跨文件或为自闭合元素' };
    }
    if (sp.openStart <= target.span.openStart && sp.closeEnd >= target.span.closeEnd) {
      return { ok: false, previewOnly: false, reason: '不能将父编组移动到其自身子图层内' };
    }
    const [unit] = movementUnits(src, /\.[cm]?js$/i.test(sp.file) && parseModuleSource(src), [sp,target.span]);
    verifyEvaluationOrder(files,sp.file,Math.min(unit.openStart,target.span.closeStart),Math.max(unit.closeEnd,target.span.closeStart));
    const del = expandLineDeletion(src, unit.openStart, unit.closeEnd);
    const indent = detectIndent(src, target.span.openStart) + '  ';
    const newline = encodeMarkup('\n', openingTagQuote(sp.file, src, target.span.closeStart));
    return {
      ok: true,
      edits: scopeStructure({files,sourceHints}, [unit,target.span], [
        { file: sp.file, start: del.start, end: del.end, before: src.slice(del.start, del.end), after: '' },
        { file: sp.file, start: target.span.closeStart, end: target.span.closeStart, before: '', after: indent+unit.raw+newline }
      ])
    };
  }

  const container = enclosingContainer(src,sp);
  if (!container) return { ok: false, previewOnly: true, reason: '未找到图层所属容器' };
  const ast = /\.[cm]?js$/i.test(sp.file) && parseModuleSource(src);
  // Only count tags observed in the same revision. Inactive alternatives can
  // occupy adjacent source offsets without ever being DOM siblings.
  const live = liveHints && new Set(liveHints.filter(h=>h.file===sp.file).map(h=>h.start));
  if (live && !live.has(sp.openStart)) unbound('所选图层不在当前画面中');
  const siblings = findSiblingSpans(src, container.openEnd, container.closeStart, ast)
    .filter(s => s.tag.toLowerCase() !== 'defs' && (!live || live.has(s.openStart)));
  const idx = siblings.findIndex(s => s.openStart === sp.openStart);
  if (idx < 0) return { ok: false, previewOnly: true, reason: '未在同级节点中定位到该图层' };
  // SVG paint order: later = higher (front/up in UI); earlier = lower (back/down in UI)
  const to = Number.isInteger(targetIndex) ? targetIndex :
    direction === 'up' ? idx + 1 : direction === 'down' ? idx - 1 : -1;
  if (to < 0 || to >= siblings.length || to === idx) {
    return { ok: false, previewOnly: false, reason: direction === 'up' ? '已位于最顶层' : '已位于最底层' };
  }
  const first = Math.min(idx,to);
  const affected = siblings.slice(first, Math.max(idx,to)+1).map(slot=>({...slot,file:sp.file}));
  const slots = movementUnits(src, ast, affected);
  verifyEvaluationOrder(files,sp.file,slots[0].openStart,slots.at(-1).closeEnd);
  for (let i=1; i<slots.length; i++) {
    const start=slots[i-1].closeEnd, end=slots[i].openStart;
    if (src.slice(start,end).replace(/<!--[\s\S]*?-->/g,'').trim())
      unbound('相邻图层之间存在无法定位的生成内容');
  }
  const reordered = [...slots];
  reordered.splice(to-first,0,...reordered.splice(idx-first,1));
  const edits = slots.map((slot,i)=>({
    file: sp.file,
    start: slot.openStart,
    end: slot.closeEnd,
    before: slot.raw,
    movedFrom: reordered[i].openStart,
    after: reordered[i].raw
  }));
  return {ok:true,edits:scopeStructure({files,sourceHints},slots,edits)};
}

module.exports = {
  setTemplateParser,
  escapeAttr,
  escapeRegExp,
  extractTemplateExpr,
  findOpeningTagEnd,
  findElementClose,
  resolveRootSvgInsertion,
  resolveInsertionPoint,
  insertionEdits,
  appendToScene,appendChild,
  parseModuleSource,
  declaredRenderFunction,
  inRenderExpression,
  clockIsStable,
  scopeStructure,
  syntaxAt,
  openingTagQuote,
  encodeMarkup,
  readAttrRawValue,
  hasDynamicExpression,
  dynamicPropertyGuard,
  resolveElementSpan,
  detectIndent,
  expandLineDeletion,
  readOpeningTagAttributes,
  upsertAttributeInOpeningTag,
  buildLayerMarkup,
  planCreateLayer,
  planDeleteLayers,
  planDuplicateLayers,
  planGroupLayers,
  planUngroupLayer,
  planReorderLayer
};
