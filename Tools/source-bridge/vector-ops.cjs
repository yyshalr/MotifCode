'use strict';

const layerOps = require('./layer-ops.cjs');

const {
  escapeAttr,
  resolveElementSpan,
  detectIndent,
  expandLineDeletion,
  resolveInsertionPoint,
  insertionEdits,
  openingTagQuote,
  encodeMarkup
} = layerOps;

const ALLOWED_VECTOR_TAGS = new Set(['path', 'rect', 'circle', 'ellipse', 'line', 'polygon', 'polyline', 'text', 'g', 'image']);
function escapeTextContent(val) {
  return String(val ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;');
}

function buildAppearanceAttrs(appearance = {}) {
  const out = {};
  if (!appearance || typeof appearance !== 'object') return out;
  const map = [
    ['fill', 'fill'],
    ['stroke', 'stroke'],
    ['strokeWidth', 'stroke-width'],
    ['fillOpacity', 'fill-opacity'],
    ['strokeOpacity', 'stroke-opacity'],
    ['strokeLineCap', 'stroke-linecap'],
    ['strokeLineJoin', 'stroke-linejoin'],
    ['strokeDashArray', 'stroke-dasharray'],
    ['strokeDashOffset', 'stroke-dashoffset'],
    ['filter', 'filter'],
    ['fillRule', 'fill-rule'],
    ['opacity', 'opacity']
  ];
  for (const [key, svgAttr] of map) {
    const val = appearance[key];
    if (val === undefined || val === null) continue;
    if (typeof val === 'number') {
      if (!Number.isFinite(val)) continue;
      out[svgAttr] = Number.isInteger(val) ? String(val) : String(Number(val.toFixed(3)));
    } else if (String(val).trim() !== '') {
      out[svgAttr] = String(val).trim();
    }
  }
  return out;
}

function serializeAttributes(attrs) {
  return Object.entries(attrs)
    .filter(([, v]) => v !== undefined && v !== null && v !== '')
    .map(([k, v]) => `${k}="${escapeAttr(v)}"`)
    .join(' ');
}

function buildVectorMarkup({layerId, label, tag = 'path', attributes = {}, textContent = null},loc) {
  const safeId = String(layerId || `vector-${Date.now()}`).replace(/[^a-zA-Z0-9_-]/g, '-');
  const safeTag = ALLOWED_VECTOR_TAGS.has(String(tag).toLowerCase()) ? String(tag).toLowerCase() : 'path';

  const isGroup = safeTag === 'g';
  const merged = {
    id: safeId, ...(label && label !== safeId ? { 'data-label': label } : {}), ...attributes
  };
  const attrStr = serializeAttributes(merged);

  let markup;
  if (isGroup) {
    markup = `${loc.indent}<g ${attrStr}>\n${loc.indent}</g>\n`;
  } else if (safeTag === 'text') {
    const body = escapeTextContent(textContent ?? label ?? 'Text');
    markup = `${loc.indent}<text ${attrStr}>${body}</text>\n`;
  } else {
    markup = `${loc.indent}<${safeTag} ${attrStr}/>\n`;
  }

  return {ok:true,layerId:safeId,markup};
}

function planCreateVectorShape(options) {
  const loc = resolveInsertionPoint(options);
  if (!loc.ok) return loc;
  const {layerId,markup}=buildVectorMarkup(options,loc);
  return {ok:true,layerId,edits:insertionEdits(loc,markup)};
}

function planBooleanOp({ files, entry, sourceIds = [], resultId, resultLabel, resultPathD, appearance = {}, keepOriginals = false, sourceHints }) {
  if (!Array.isArray(sourceIds) || sourceIds.length < 2 || new Set(sourceIds).size!==sourceIds.length ||
      sourceIds.some(id=>typeof id!=='string' || !id.trim())) {
    return { ok: false, previewOnly: false, reason: '布尔运算需要至少选择 2 个矢量图层' };
  }
  if (typeof resultPathD !== 'string' || !resultPathD.trim()) {
    return { ok: false, previewOnly: false, reason: '布尔运算结果为空路径，未修改源码' };
  }

  const spans = [];
  for (const id of sourceIds) {
    const found = resolveElementSpan(files, id, sourceHints?.[id]);
    if (!found.ok) return found;
    spans.push(found.span);
  }
  // Source order is supplied back-to-front. The caller serializes the result
  // in the parent space of the last operand. Do not change its insertion parent.
  const roots = spans;
  if (roots.some((a,i)=>roots.some((b,j)=>i!==j && b.file===a.file && b.openStart<=a.openStart && b.closeEnd>=a.closeEnd)))
    return {ok:false,reason:'不能同时合并同一对象或其后代'};

  const file = roots[0].file;
  if (!roots.every(r => r.file === file)) {
    return { ok: false, previewOnly: true, reason: '暂不支持跨源码文件的布尔运算替换' };
  }

  const src = files[file];
  const topmost = roots[roots.length - 1];
  const indent = detectIndent(src, topmost.openStart);
  const safeId = String(resultId || `bool-${Date.now()}`).replace(/[^a-zA-Z0-9_-]/g, '-');
  const label = resultLabel || safeId;
  const attrs = {
    id: safeId,
    'data-label': label,
    d: resultPathD.trim(),
    ...buildAppearanceAttrs(appearance)
  };
  if (!attrs.fill && !attrs.stroke) {
    attrs.fill = '#7966E9';
  }
  const quote = openingTagQuote(file, src, topmost.openStart);
  const markup = `<path ${serializeAttributes(attrs)}/>`;

  if (keepOriginals) {
    return {
      ok: true,
      layerId: safeId,
      edits: layerOps.scopeStructure({files,sourceHints},roots,[
        { file, start: topmost.closeEnd, end: topmost.closeEnd, before: '', after: encodeMarkup("\n"+indent+markup,quote) }
      ])
    };
  }

  const edits = [];
  for (let i = 0; i < roots.length - 1; i++) {
    const del = expandLineDeletion(src, roots[i].openStart, roots[i].closeEnd);
    edits.push({ file, start: del.start, end: del.end, before: src.slice(del.start, del.end), after: '' });
  }
  edits.push({ file, start: topmost.openStart, end: topmost.closeEnd, before: topmost.raw, after: encodeMarkup(markup, quote) });
  return { ok: true, layerId: safeId, edits: layerOps.scopeStructure({files,sourceHints},roots,edits) };
}

function planImportSVG({ files, entry, file, parentId, markup, defsMarkup = null, sourceHint }) {
  if (typeof markup !== 'string' || !markup.trim()) {
    return { ok: false, previewOnly: false, reason: '导入的 SVG 不包含有效可见矢量内容' };
  }
  const loc = resolveInsertionPoint({ files, entry, file, parentId, sourceHint });
  if (!loc.ok) return loc;

  const definitions = defsMarkup?.trim() ? `<defs>${defsMarkup}</defs>
` : '';
  const block = `
${loc.indent}${definitions}${markup.trim()}
`;
  return {ok:true,targetFile:loc.targetFile,edits:insertionEdits(loc,block)};
}

module.exports = {
  buildVectorMarkup,
  planCreateVectorShape,
  planBooleanOp,
  planImportSVG
};
