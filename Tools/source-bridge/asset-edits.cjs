'use strict';

const fs = require('node:fs');
const path = require('node:path');
const vectorOps = require('./vector-ops.cjs');

// MARK: - PNG / JPG / Audio Asset Import (Never Mutates Source Files)

function sanitizeAssetFilename(originalPath, existingPaths = []) {
  const ext = path.extname(originalPath).toLowerCase() || '.png';
  const base = path.basename(originalPath, path.extname(originalPath))
    .replace(/[^a-zA-Z0-9_-]+/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, 40) || 'asset';
  let rel = `assets/${base}${ext}`;
  const used = new Set(existingPaths);
  let n = 2;
  while (used.has(rel)) {
    rel = `assets/${base}-${n}${ext}`;
    n++;
  }
  return rel;
}

function planImportImageAsset({ files, entry, file, existingAssets = [], sourcePath, x = 0, y = 0, width, height, transform, label = null, parentId = null, layerId = null, sourceHint }) {
  if (!sourcePath || !fs.existsSync(sourcePath)) {
    return { ok: false, reason: `图像源文件不存在: ${sourcePath}` };
  }
  const ext = path.extname(sourcePath).toLowerCase();
  if (!['.png', '.jpg', '.jpeg', '.webp', '.gif'].includes(ext)) {
    return { ok: false, reason: `不支持的图像格式: ${ext}（支持 PNG/JPG/JPEG/WebP/GIF）` };
  }
  const bytes = fs.readFileSync(sourcePath);
  if (![x,y].every(Number.isFinite) || [width,height].some(v=>v!=null && (!Number.isFinite(v) || v<0)))
    return {ok:false,reason:'无效的图像坐标或尺寸'};

  const assetRelPath = sanitizeAssetFilename(sourcePath, existingAssets);
  const safeId = String(layerId || `img-${path.basename(assetRelPath, ext).replace(/[^a-zA-Z0-9_-]/g, '-')}`).slice(0, 48);
  const safeLabel = label || path.basename(sourcePath);

  // Module frames are inserted into the project-root harness document; an HTML/SVG entry owns its URL.
  const base = /\.(?:html?|svg)$/i.test(entry) ? path.posix.dirname(entry) : '.';
  const relative = path.posix.relative(base, assetRelPath);
  const href = relative.startsWith('../') ? relative : `./${relative}`;
  const plan = vectorOps.planCreateVectorShape({
    files,
    entry,
    file,
    parentId,
    sourceHint,
    layerId: safeId,
    label: safeLabel,
    tag: 'image',
    attributes: {
      href,
      x, y, width:width || undefined, height:height || undefined,
      preserveAspectRatio: 'xMidYMid meet', transform
    }
  });
  if (!plan.ok) return plan;

  return {
    ok: true,
    layerId: plan.layerId,
    assetRelPath,
    bytes,
    width,
    height,
    href,
    edits: plan.edits
  };
}

function planImportAudioAsset({ existingAssets = [], sourcePath }) {
  if (!sourcePath || !fs.existsSync(sourcePath)) {
    return { ok: false, reason: `音频源文件不存在: ${sourcePath}` };
  }
  const ext = path.extname(sourcePath).toLowerCase();
  if (!['.wav', '.mp3', '.m4a', '.flac', '.aiff', '.aif', '.aac'].includes(ext)) {
    return { ok: false, reason: `不支持的音频格式: ${ext}` };
  }
  const bytes = fs.readFileSync(sourcePath);
  const assetRelPath = sanitizeAssetFilename(sourcePath, existingAssets);
  return { ok: true, assetRelPath, bytes, fileName: path.basename(assetRelPath) };
}

module.exports = {planImportImageAsset,planImportAudioAsset};
