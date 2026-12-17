'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { createHash } = require('node:crypto');
const { execFileSync } = require('node:child_process');
const { readBytes } = require('./resources.cjs');

const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');
const bom = Buffer.from([0xef, 0xbb, 0xbf]);
const failure = (code, message, details = {}) => Object.assign(new Error(message), { code, ...details });

function deepFreeze(value) {
  if (value && typeof value === 'object' && !Object.isFrozen(value)) {
    Object.freeze(value);
    for (const child of Object.values(value)) deepFreeze(child);
  }
  return value;
}

function targetPath(root, file, allowMissing = false) {
  if (typeof file !== 'string' || !file || path.isAbsolute(file) || file.includes('\0') ||
      file.split(/[\\/]/).some(part => ['', '.', '..'].includes(part)) || file.includes('\\')) {
    throw failure('UNSAFE_PATH', 'Expected a canonical project-relative file path');
  }
  const target = path.join(root, file);
  // Reject symlinks in the root or any parent of the file as well as at the leaf.
  if (fs.realpathSync(path.dirname(target)) !== path.dirname(target) || fs.lstatSync(target,{throwIfNoEntry:!allowMissing})?.isSymbolicLink()) {
    throw failure('UNSAFE_PATH', 'Symbolic links are not editable: ' + file, { file });
  }
  return target;
}

function readRecord(root, file, maxBytes = Infinity) {
  const target = targetPath(root, file);
  const fd = fs.openSync(target, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
  try {
    const stat = fs.fstatSync(fd);
    if (!stat.isFile() || stat.nlink!==1) throw failure('UNSAFE_PATH', 'Expected a single-linked regular file: ' + file, { file });
    if (stat.size > maxBytes) throw failure('TOO_LARGE', 'Source exceeds the snapshot limit: ' + file, {file});
    const bytes = maxBytes === Infinity ? fs.readFileSync(fd) : readBytes(fd,0,stat.size);
    const live=fs.lstatSync(target);
    if (fs.realpathSync(target)!==target || stat.dev!==live.dev || stat.ino!==live.ino || stat.ctimeMs!==live.ctimeMs)
      throw failure('SAVE_RACE','Source changed while reading: '+file,{file});
    let text;
    try { text = new TextDecoder('utf-8', { fatal: true }).decode(bytes); } catch { /* rejected below */ }
    if (text === undefined || text.includes('\0')) {
      throw failure('ENCODING', 'Editable source must be UTF-8 text: ' + file, { file, hash: sha256(bytes) });
    }
    return { text, hash: sha256(bytes), bom: bytes.subarray(0, 3).equals(bom), stat };
  } finally { fs.closeSync(fd); }
}

function sameFileState(a, b) {
  return a.dev === b.dev && a.ino === b.ino && a.mode === b.mode && a.nlink === b.nlink &&
    a.uid === b.uid && a.gid === b.gid && a.mtimeMs === b.mtimeMs;
}

function encoded(text, record) {
  return Buffer.from(record.bom ? '\uFEFF' + text : text, 'utf8');
}

// One contiguous line hunk also preserves intervening context between disjoint edits.
function diff(before, after) {
  if (before === after) return '';
  const a = before.split('\n'), b = after.split('\n');
  let start = 0, endA = a.length, endB = b.length;
  while (start < endA && start < endB && a[start] === b[start]) start++;
  while (endA > start && endB > start && a[endA - 1] === b[endB - 1]) { endA--; endB--; }
  const span = end => (end === start ? start : start + 1) + ',' + (end - start);
  return ['@@ -' + span(endA) + ' +' + span(endB) + ' @@',
    ...a.slice(start, endA).map(line => '-' + line), ...b.slice(start, endB).map(line => '+' + line)].join('\n');
}

function copyMetadata(target, stage) {
  // macOS cp -p carries ACLs and extended attributes; Node copyFile alone drops xattrs.
  if (process.platform === 'darwin') execFileSync('/bin/cp', ['-p', target, stage]);
  else fs.copyFileSync(target, stage, fs.constants.COPYFILE_EXCL);
}

function stageSource(backup, stage, bytes, original) {
  copyMetadata(backup, stage);
  const fd = fs.openSync(stage, 'r+');
  try {
    fs.ftruncateSync(fd, 0);
    fs.writeFileSync(fd, bytes);
    const copied = fs.fstatSync(fd);
    if (copied.uid !== original.uid || copied.gid !== original.gid) fs.fchownSync(fd, original.uid, original.gid);
    if ((copied.mode & 0o7777) !== (original.mode & 0o7777)) fs.fchmodSync(fd, original.mode & 0o7777);
    fs.fsyncSync(fd);
  } finally { fs.closeSync(fd); }
}

class Workspace {
  #root;
  #analyze;
  #revisionScope;
  #disk = new Map();
  #files;
  #revision;
  #preview;
  #mapped;
  #baseline;
  #auto = true;

  static open(root, paths, analyze, options) { return new Workspace(root, paths, analyze, options); }

  constructor(root, paths, analyze, options = {}) {
    this.#root = fs.realpathSync(root);
    this.#analyze = analyze;
    this.#revisionScope = options.revisionScope;
    const entries = [], identities = new Set();
    for (const file of paths) {
      const record = options.records?.get(file) ?? readRecord(this.#root, file);
      const identity = record.stat.dev + ':' + record.stat.ino;
      if (identities.has(identity)) throw failure('UNSAFE_PATH', 'Duplicate file identity: ' + file, { file });
      identities.add(identity);
      this.#disk.set(file, record);
      entries.push([file, record.text]);
    }
    this.#useFiles(Object.fromEntries(entries));
    this.error = null;
    try { this.#baseline = this.#preview = this.#mapped = this.#validate(); }
    catch (error) {
      if (!options.allowInvalid) throw error;
      this.error = error;
      this.#baseline = this.#preview = this.#mapped = Object.freeze({id:this.#revision,files:this.files,
        model:deepFreeze({properties:[],objects:[],compatibility:'unsupported'})});
    }
    this.saveWarnings = [];
  }

  get files() { return this.#files; }
  get model() { return this.#mapped.model; }
  get modelRevision() { return this.#mapped.id; }
  get revision() { return this.#revision; }
  get autoUpdate() { return this.#auto; }
  get baseline() { return this.#baseline; }
  get dirty() {
    if (Object.keys(this.#files).length!==this.#disk.size) return true;
    for (const [file, record] of this.#disk) if (this.#files[file] !== record.text) return true;
    return false;
  }
  snapshot() { return this.#preview; }

  #useFiles(files) {
    this.#files = Object.freeze(files);
    const entries = Object.keys(files).sort().map(file => [file,
      this.#revisionScope && this.#disk.get(file)?.bom ? '\uFEFF'+files[file] : files[file]]);
    this.#revision = sha256(JSON.stringify(this.#revisionScope ? [this.#revisionScope(),entries] : entries));
  }

  #validate() {
    const model = this.#analyze(this.#files);
    const ids = new Set(), hashes = new Map();
    for (const p of model.properties) {
      if (!p.editable) continue;
      const source = this.#files[p.file];
      if (typeof source !== 'string' || !p.id || ids.has(p.id) ||
          !Number.isSafeInteger(p.start) || !Number.isSafeInteger(p.end) ||
          p.start < 0 || p.start >= p.end || p.end > source.length || source.slice(p.start, p.end) !== p.value) {
        throw failure('INVALID_MAPPING', 'Invalid source range: ' + p.id, { file: p.file });
      }
      if (p.sourceHash) {
        if (!hashes.has(p.file)) hashes.set(p.file, sha256(source));
        if (hashes.get(p.file) !== p.sourceHash) throw failure('INVALID_MAPPING', 'Source hash mismatch: ' + p.id, { file: p.file });
      }
      ids.add(p.id);
    }
    return Object.freeze({ id: this.#revision, files: this.#files, model: deepFreeze(model) });
  }

  #synchronize(publish) {
    try {
      this.#mapped = this.#validate();
      if (publish) this.#preview = this.#mapped;
      this.error = null;
    }
    catch (error) { this.error = error; }
    return this.#preview;
  }

  refresh() { return this.#synchronize(true); }
  reanalyze() { this.#useFiles(this.#files);return this.refresh(); }

  setAutoUpdate(enabled) {
    this.#auto = Boolean(enabled);
    if (this.#auto) this.refresh();
  }

  // Rollback of a private in-memory candidate must still work if the disk changed meanwhile.
  checkpoint() {
    const files=this.#files, mapped=this.#mapped, preview=this.#preview, error=this.error;
    return () => {
      this.#useFiles(files);
      this.#mapped=mapped;
      this.#preview=preview;
      this.error=error;
    };
  }

  replaceTransactionFiles(replacements, {allowInvalid=false, additions=[], release=[]} = {}) {
    const entries=Object.entries(replacements);
    if (!entries.length && !release.length) return;
    const creating=new Set(additions);
    for (const file of creating) {
      if (!/^assets\/[a-zA-Z0-9_-]+\.(?:css|html?|m?js|svg)$/.test(file) ||
          Object.hasOwn(this.#files,file) || !Object.hasOwn(replacements,file))
        throw failure('UNTRACKED','Expected a new editable library file: '+file);
    }
    for (const [file,text] of entries) {
      if (!Object.hasOwn(this.#files,file) && !creating.has(file)) throw failure('UNTRACKED','File is outside this workspace: '+file,{file});
      if (typeof text!=='string' || !text.isWellFormed() || text.includes('\0'))
        throw failure('ENCODING','Expected valid Unicode text',{file});
      if (this.#disk.has(file)) this.#check(file);
      else {
        const dir=path.join(this.#root,'assets');
        const st=fs.lstatSync(dir,{throwIfNoEntry:false});
        if (st && (!st.isDirectory() || fs.realpathSync(dir)!==dir || fs.lstatSync(path.join(this.#root,file),{throwIfNoEntry:false})))
          throw failure('CONFLICT','Imported source destination already exists or is unsafe: '+file);
      }
    }
    const previous=this.#files;
    const next={...previous,...replacements};
    for (const file of release) {
      if (this.#disk.has(file) || !Object.hasOwn(previous,file)) throw failure('UNTRACKED','Cannot release a saved file');
      delete next[file];
    }
    this.#useFiles(next);
    let mapped;
    try { mapped=this.#validate(); }
    catch (error) {
      if (!allowInvalid) {this.#useFiles(previous);throw error;}
      this.error=error;
    }
    if (mapped) {
      this.error=null;
      this.#mapped=mapped;
      if (this.#auto) this.#preview=mapped;
    }
  }

  // Adopt the reviewed disk baseline without reviving deleted paths.
  rebase(next, resolutions) {
    const entries = [...next.#disk];
    const adapt = (files, current) => Object.freeze(Object.fromEntries(entries.map(([file,record]) => {
      const choice = resolutions.get(file);
      let value = record.text;
      if (choice?.choice === 'merge' && current) value = choice.text;
      else if ((!current || choice?.choice !== 'disk') && Object.hasOwn(files,file) &&
          (files[file] !== this.#disk.get(file)?.text || (current && choice?.choice === 'draft'))) value = files[file];
      return [file,value];
    })));
    const files = {...adapt(this.#files,true)};
    for (const [file,text] of Object.entries(this.#files)) if (!this.#disk.has(file)) {
      if (next.#disk.has(file)) throw failure('CONFLICT','Imported source collided with an external file: '+file);
      files[file]=text;
    }
    this.#disk = new Map(next.#disk);
    this.#baseline = next.#baseline;
    this.#useFiles(files);
    this.#synchronize(this.#auto);
  }

  #check(file, expected = this.#disk.get(file).hash) {
    const base = this.#disk.get(file);
    let record;
    try { record = readRecord(this.#root, file); }
    catch (error) {
      if (error.code !== 'ENOENT' && error.code !== 'ENCODING') throw error;
      record = { hash: error.hash ?? null, text: null };
    }
    if (record.hash === expected && record.text !== null) return record;
    let diskDiff;
    if (record.text === null) diskDiff = record.hash ? '[non UTF-8 source]' : '[file deleted]';
    else {
      const header = base.bom === record.bom ? '' : (record.bom ? '+ UTF-8 BOM' : '- UTF-8 BOM');
      diskDiff = [header, diff(base.text, record.text)].filter(Boolean).join('\n');
    }
    const conflict = {
      file, baseHash: base.hash, diskHash: record.hash, draftHash: sha256(encoded(this.#files[file], base)),
      diskDiff, draftDiff: diff(base.text, this.#files[file])
    };
    throw failure('CONFLICT', 'Disk changed: ' + file + '. Review both diffs, then resolve against diskHash or cancel.', { conflicts: [conflict] });
  }

  save(journal, checkDependencies, assets=new Map()) {
    this.saveWarnings = [];
    const additions=Object.entries(this.#files).filter(([file])=>!this.#disk.has(file));
    if (additions.length) {
      if (!journal) throw failure('UNTRACKED','New sources require a journaled save');
      assets=new Map(assets);
      for (const [file,text] of additions) {
        if (assets.has(file)) throw failure('CONFLICT','Source and resource target the same path: '+file);
        assets.set(file,Buffer.from(text));
      }
    }
    if (journal) return journal.exclusive(() => {
      checkDependencies?.();
      if (!this.dirty && assets.size===0) return this.#saveLocked(undefined,checkDependencies);
      journal.begin();
      let result;
      try {
        if (assets.size) journal.ensureAssetDirectory();
        result = this.#saveLocked(journal,checkDependencies,assets);
      } catch (error) {
        if (error.code !== 'RECOVERY_REQUIRED') journal.abort();
        throw error;
      }
      journal.recover();
      return result;
    });
    if (!this.dirty) return this.#saveLocked();
    if (fs.realpathSync(this.#root) !== this.#root) throw failure('UNSAFE_PATH', 'Project root moved');
    const lock = path.join(this.#root, '.shalr-motion-save.lock');
    try { fs.mkdirSync(lock, { mode: 0o700 }); }
    catch (error) {
      if (error.code === 'EEXIST') throw failure('SAVE_BUSY', 'A save or an unrecovered lock exists: ' + lock, { lock });
      throw error;
    }
    try { return this.#saveLocked(); }
    finally {
      try { fs.rmdirSync(lock); }
      catch (error) { this.saveWarnings.push({ dir: lock, reason: error.message }); }
    }
  }

  #saveLocked(journal,checkDependencies,assets=new Map()) {
    let snapshot;
    try { snapshot = this.#validate(); this.error = null; }
    catch (error) { this.error = error; throw error; }
    const current = new Map(), conflicts = [];
    for (const file of this.#disk.keys()) {
      try { current.set(file, this.#check(file)); }
      catch (error) {
        if (error.code !== 'CONFLICT') throw error;
        conflicts.push(...error.conflicts);
      }
    }
    if (conflicts.length) throw failure('CONFLICT', 'Review both diffs; cancel or resolve(file, diskHash, mergedText) before retrying.', { conflicts });

    const stages = [];
    try {
      for (const [file, record] of current) {
        if (this.#files[file] === record.text) continue;
        if (!record.bom && this.#files[file].startsWith('\uFEFF')) {
          throw failure('ENCODING', 'Remove the pasted leading BOM to preserve the unmarked UTF-8 encoding: ' + file, { file });
        }
        const target = targetPath(this.#root, file);
        if (record.stat.nlink !== 1) throw failure('UNSAFE_PATH', 'Refusing to replace multiply linked source: ' + file);
        const dir = journal ? journal.allocate(file) : fs.mkdtempSync(path.join(path.dirname(target), '.shalr-motion-save-'));
        const item = { file, target, dir, backup: path.join(dir, 'original'), next: path.join(dir, 'next') };
        stages.push(item);
        const bytes = encoded(this.#files[file], record);
        item.nextHash = sha256(bytes);
        // A separate inode keeps the backup intact if an external writer has the old file open.
        copyMetadata(target, item.backup);
        if (sha256(fs.readFileSync(item.backup)) !== record.hash) {
          this.#check(file);
          throw failure('SAVE_RACE', 'Source changed while capturing the backup: ' + file, { file });
        }
        stageSource(item.backup, item.next, bytes, record.stat);
        item.stagedStat = fs.statSync(item.next);
      }
      for (const [file,bytes] of assets) {
        if (!file.startsWith('assets/') || path.posix.dirname(file)!=='assets')
          throw failure('UNSAFE_PATH','Expected an asset in the project asset directory',{file});
        const target=targetPath(this.#root,file,true);
        if (fs.lstatSync(target,{throwIfNoEntry:false})) throw failure('CONFLICT','Imported asset destination already exists',{file});
        const dir=journal.allocate(file), next=path.join(dir,'next');
        fs.writeFileSync(next,bytes,{flag:'wx',flush:true});
        stages.push({file,target,dir,next,added:true,nextHash:sha256(bytes),stagedStat:fs.lstatSync(next)});
      }
      journal?.prepare(stages,current);
      for (const item of stages) {
        if (item.added) {
          targetPath(this.#root,item.file,true);
          fs.linkSync(item.next,item.target);
          item.promoted=true;
          fs.unlinkSync(item.next);
          continue;
        }
        const { stat } = this.#check(item.file), previous = current.get(item.file).stat;
        if (!sameFileState(stat, previous)) {
          throw failure('SAVE_RACE', 'Source identity or permissions changed: ' + item.file, { file: item.file });
        }
        fs.renameSync(item.next, item.target);
        item.promoted = true;
      }
      // Catch external edits to unchanged dependencies or an already promoted file.
      const promoted = new Map(stages.map(item => [item.file, item]));
      for (const [file, record] of current) {
        const item = promoted.get(file);
        const next = this.#check(file, item?.nextHash ?? record.hash);
        if (!sameFileState(next.stat, item?.stagedStat ?? record.stat)) {
          throw failure('SAVE_RACE', 'Source identity or metadata changed during save: ' + file, { file });
        }
        current.set(file, next);
      }
      const added=new Map();
      for (const item of stages.filter(item=>item.added)) {
        const target=targetPath(this.#root,item.file), stat=fs.lstatSync(target);
        if (!sameFileState(stat,item.stagedStat) || sha256(fs.readFileSync(target))!==item.nextHash)
          throw failure('SAVE_RACE','Imported asset changed during save',{file:item.file});
        if (Object.hasOwn(this.#files,item.file)) {
          const source=readRecord(this.#root,item.file);
          if (source.hash!==item.nextHash || !sameFileState(source.stat,stat) || source.text!==this.#files[item.file])
            throw failure('SAVE_RACE','Imported source changed during save',{file:item.file});
          current.set(item.file,source);
        }
        added.set(item.file,{stat,hash:item.nextHash});
      }
      checkDependencies?.(current,added);
      journal?.commit(stages);
    } catch (error) {
      if (error.code==='RECOVERY_REQUIRED') throw error;
      const recovery = [];
      for (const item of stages.toReversed()) {
        if (!item.promoted) continue;
        try {
          if (item.added) {
            const target=targetPath(this.#root,item.file), stat=fs.lstatSync(target);
            if (stat.ino!==item.stagedStat.ino || stat.dev!==item.stagedStat.dev ||
                sha256(fs.readFileSync(target))!==item.nextHash) throw Error('Imported asset changed after promotion');
            fs.unlinkSync(target);
            continue;
          }
          const live = this.#check(item.file, item.nextHash);
          if (!sameFileState(live.stat, item.stagedStat)) throw new Error('File identity or metadata changed after promotion');
          if (sha256(fs.readFileSync(item.backup)) !== this.#disk.get(item.file).hash) throw new Error('Original backup also changed');
          targetPath(this.#root,item.file);
          fs.renameSync(item.backup, item.target);
        } catch (cause) {
          item.retain = true;
          recovery.push({ file: item.file, backup: item.backup, reason: cause.message });
        }
      }
      if (recovery.length) throw failure('RECOVERY_REQUIRED', 'External changes or I/O errors prevented rollback; inspect retained backups.', { cause: error, recovery });
      throw error;
    } finally {
      for (const item of stages) {
        if (!journal && !item.retain) {
          try {
            if (fs.realpathSync(item.dir) !== item.dir) throw new Error('Staging directory moved');
            for (const file of [item.next, item.backup]) fs.rmSync(file, { force: true });
            fs.rmdirSync(item.dir);
          } catch (error) { this.saveWarnings.push({ dir: item.dir, reason: error.message }); }
        }
      }
    }
    this.#disk = current;
    this.#baseline = this.#mapped = snapshot;
    if (this.#auto) this.#preview = snapshot;
    return snapshot;
  }
}

module.exports = { Workspace, readRecord, diff };
