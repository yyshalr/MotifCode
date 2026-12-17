'use strict';

const {createHash, randomUUID} = require('node:crypto');
const hash = value => createHash('sha256').update(value).digest('hex');

// A source anchor is independent of DOM order. Keep the original key when an
// accepted edit changes a tag's attributes, moves a fragment or wraps a call.
// The sidecar only needs exceptions to keys derived from the saved source.
function anchors(table,files,aliases = {}) {
  for (const item of table) {
    if (item.kind === 'container' || item.sourceIndex!=null) continue;
    const text = files[item.file].slice(item.start,item.end);
    item.anchor = hash(JSON.stringify([item.file,item.stableKey,item.tag ?? item.callee,text]));
    const key = aliases[item.anchor];
    item.stableKey = typeof key==='string' && /^[a-f0-9]{64}$/.test(key) ? key : item.anchor;
  }
  inheritKeys(table);
}

function inheritKeys(table) {
  for (const item of table) {
    if (item.sourceIndex!=null) item.stableKey=table[item.sourceIndex].stableKey;
    if (item.kind === 'container') item.stableKey = table[item.index-1].stableKey;
  }
}

// Prove which contiguous source bytes survive in a replacement. A label,
// element type or matching opening tag elsewhere is not evidence of a move.
function transfer(edit, start, length, at) {
  edit.kept = {start,end:start+length,offset:at-start};
}

function changedOffsets(edits, source) {
  let offset = 0;
  const ranges = edits.slice().reverse().sort((a,b)=>a.start-b.start || a.end-b.end).map(edit=>{
    const text = edit.after ?? edit.replacement ?? edit.text ?? '';
    const mapped = {start:edit.start,end:edit.end,at:edit.start+offset,text,from:edit.movedFrom};
    if (edit.placementAnchor!=null) mapped.placementAnchor=edit.placementAnchor;
    if (edit.memberAnchors) mapped.memberAnchors=edit.memberAnchors;
    offset += text.length - edit.end + edit.start;
    return mapped;
  });
  const moves = new Map(ranges.filter(e=>e.from!=null).map(e=>[e.from,e]));
  for (const edit of ranges) {
    const raw = source.slice(edit.start,edit.end);
    const moved = moves.get(edit.start);
    if (moved && moved.text===raw) {
      transfer(edit,edit.start,raw.length,moved.at);
    } else if (edit.from==null && raw && edit.text) {
      // Wrapping a call (or unwrapping a group) also transports its descendants.
      const inner = edit.text.indexOf(raw), outer = raw.indexOf(edit.text);
      if (inner>=0 && inner===edit.text.lastIndexOf(raw))
        transfer(edit,edit.start,raw.length,edit.at+inner);
      else if (outer>=0 && outer===raw.lastIndexOf(edit.text))
        transfer(edit,edit.start+outer,edit.text.length,edit.at);
    }
  }
  // Grouping preserves the complete ordered list of fragments, including
  // byte-identical siblings. Reparenting transports a single such fragment.
  const inserted = ranges.filter(e=>e.text);
  if (moves.size===0 && ranges.length>1 && inserted.length===1) {
    const target = inserted[0];
    const group = target.start===target.end ? null : target.text.match(/^<g\b[^>]*>/);
    const fragments = ranges.filter(e=>e.end>e.start);
    let cursor = group?.[0].length ?? 0;
    const copies = [];
    for (const edit of fragments) {
      const before = source.slice(edit.start,edit.end), raw = before.trim();
      const start = target.text.indexOf(raw,cursor);
      if (!raw || start<0 || target.text.slice(cursor,start).trim()) break;
      copies.push([edit,edit.start+before.indexOf(raw),raw.length,target.at+start]);
      cursor = start+raw.length;
    }
    if (copies.length===fragments.length && target.text.slice(cursor).trim()===(group ? '</g>' : ''))
      for (const copy of copies) transfer(...copy);
  }
  return ranges;
}

function relocate(item, ranges) {
  let offset = 0;
  for (const edit of ranges) {
    if (item.kind==='placement' && edit.start===item.start && edit.memberAnchors?.[item.placementMember]!=null)
      return edit.at+edit.memberAnchors[item.placementMember];
    if (item.kind==='placement' && edit.start===item.start && edit.placementAnchor!=null)
      return edit.at+edit.placementAnchor;
    if (edit.end<=item.start) {
      offset += edit.text.length - (edit.end-edit.start);
      continue;
    }
    if (item.start<edit.start) break;
    const kept = edit.kept;
    if (kept && item.start>=kept.start && item.end<=kept.end) return item.start+kept.offset;
    if (!kept && edit.from==null && item.kind==='effect' && edit.start===item.start && edit.end===item.end &&
        edit.text.length) return edit.at;
    if (!kept && edit.from==null && item.tag && edit.start===item.start && edit.end===item.end &&
        /^<[\w:-]+/.test(edit.text)) return edit.at;
    return null;
  }
  return item.start+offset;
}

function rebase(before,after,files,groups,aliases={}) {
  const slots = new Map();
  const id = (item,pos)=>JSON.stringify([item.file,pos,item.kind,item.placementMember]);
  for (const item of after) if (item.anchor) slots.set(id(item,item.start),item);
  const changes = new Map([...groups].map(([file,edits])=>[file,changedOffsets(edits,files[file])]));
  const assigned = new Set();
  for (const item of before) {
    if (!item.anchor) continue;
    const ranges = changes.get(item.file);
    const pos = ranges ? relocate(item,ranges) : item.start;
    if (pos==null) continue;
    const next = slots.get(id(item,pos));
    if (!next || assigned.has(next) || item.mechanism!==next.mechanism || (item.callee && item.callee!==next.callee)) continue;
    if (item.tag && (item.idAttr!==next.idAttr || (item.tag!==next.tag &&
        !(next.tag==='path' && /^(circle|ellipse|rect|line|polyline|polygon)$/.test(item.tag))))) continue;
    next.stableKey = item.stableKey;
    assigned.add(next);
  }
  for (const item of after) {
    if (!item.anchor || assigned.has(item)) continue;
    // A fresh shape can have the exact anchor of one deleted several
    // revisions ago. Only a proven transfer may reuse an existing key.
    item.stableKey = hash(randomUUID());
  }
  inheritKeys(after);
  // A document trace covers the current entry only. Retire its former anchors
  // without discarding the saved identities of other entries in this workspace.
  const updated={...aliases};
  for (const item of before) if (item.anchor) delete updated[item.anchor];
  for (const item of after) if (item.anchor && item.anchor!==item.stableKey) updated[item.anchor]=item.stableKey;
  return updated;
}

module.exports={anchors,rebase};
