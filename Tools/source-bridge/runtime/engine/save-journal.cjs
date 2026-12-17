'use strict';
const fs = require('node:fs');
const path = require('node:path');
const {randomUUID,createHash} = require('node:crypto');
const {DatabaseSync} = require('node:sqlite');
const hash = bytes => createHash('sha256').update(bytes).digest('hex');
const key = stat => stat && stat.dev+':'+stat.ino;

function syncPath(location) {
  const fd = fs.openSync(location, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW);
  try { fs.fsyncSync(fd); } finally { fs.closeSync(fd); }
}
function identity(st) {
  return [st.dev,st.ino,st.mode,st.uid,st.gid,st.nlink,st.mtimeMs].join('/');
}
function blocked(message, details = {}) {
  return Object.assign(Error(message),{code:'RECOVERY_REQUIRED',...details});
}

// The OS releases the SQLite writer lock on process death. The write-ahead manifest is
// separate from that transaction, in trusted app data, and survives the writer's rollback.
class SaveJournal {
  static manifestPath(root,appData) {
    return path.join(appData,'save-transactions',hash(root),'transaction.json');
  }
  constructor(root,appData) {
    this.root = root;
    this.rootKey=key(fs.lstatSync(root));
    this.lock=path.join(root,'.shalr-motion-save.lock');
    this.manifest = SaveJournal.manifestPath(root,appData);
    this.home = path.dirname(this.manifest);
    fs.mkdirSync(this.home,{recursive:true,mode:0o700});
  }
  exclusive(action) {
    const db = new DatabaseSync(path.join(this.home,'writer.sqlite'));
    try {
      try { db.exec('BEGIN IMMEDIATE'); }
      catch (error) {
        if ([5,6].includes(error.errcode)) throw Object.assign(Error('Another process is saving this project'),{code:'SAVE_BUSY'});
        throw error;
      }
      this.recover();
      this.assertAvailable();
      return action();
    } finally { db.close(); }
  }
  assertAvailable() {
    this.safe(this.root);
    if (key(fs.lstatSync(this.root))!==this.rootKey) throw blocked('Project directory identity changed');
    if (fs.lstatSync(this.lock,{throwIfNoEntry:false})) throw Object.assign(Error('Another save owns the project lock'),{code:'SAVE_BUSY'});
  }
  store() {
    const temp = this.manifest + '.next';
    fs.writeFileSync(temp,JSON.stringify(this.tx),{mode:0o600});
    syncPath(temp);
    fs.renameSync(temp,this.manifest);
    syncPath(this.home);
  }
  begin() {
    this.tx = {schema:1,root:this.root,rootKey:this.rootKey,token:'.shalr-motion-owner-'+randomUUID(),phase:'planning',items:[]};
    this.store();
    // A hard link publishes an initialized owner inode atomically, including across app-data profiles.
    const owner=path.join(this.root,this.tx.token);
    try {
      fs.writeFileSync(owner,'',{flag:'wx',mode:0o600});
      this.tx.ownerKey=key(fs.lstatSync(owner));
      this.store();
      fs.linkSync(owner,this.lock);
      syncPath(this.root);
    } catch (error) {
      this.recover();
      if (error.code==='EEXIST') throw Object.assign(Error('Another process owns the project lock'),{code:'SAVE_BUSY'});
      throw error;
    }
  }
  ensureAssetDirectory() {
    const dir=path.join(this.root,'assets');
    const existing=fs.lstatSync(dir,{throwIfNoEntry:false});
    if (existing) {
      if (!existing.isDirectory()) throw blocked('Asset directory is unavailable');
      this.safe(dir);
      return;
    }
    fs.mkdirSync(dir);
    this.tx.createdAssetDirectory=key(fs.lstatSync(dir));
    this.store();
  }
  allocate(file) {
    const relativeDir = path.join(path.dirname(file),'.shalr-motion-save-'+randomUUID());
    const dir = path.join(this.root,relativeDir);
    this.tx.items.push({file,relativeDir});
    this.store();
    fs.mkdirSync(dir,{mode:0o700});
    this.tx.items.at(-1).dirKey=key(fs.lstatSync(dir));
    this.store();
    return dir;
  }
  prepare(stages,current) {
    this.tx.items.forEach((item,i) => {
      const stage = stages[i], original = current.get(item.file);
      Object.assign(item,{newHash:stage.nextHash,newId:identity(stage.stagedStat)});
      if (stage.added) {
        Object.assign(item,{added:true,newKey:key(stage.stagedStat)});
        syncPath(stage.next);
      } else {
        Object.assign(item,{oldHash:original.hash,oldId:identity(original.stat),
          backupId:identity(fs.statSync(stage.backup))});
        syncPath(stage.backup);
      }
      syncPath(stage.dir);
      syncPath(path.dirname(stage.dir));
    });
    this.tx.phase='prepared';
    this.store();
  }
  commit(stages) {
    for (const parent of new Set(stages.map(item=>path.dirname(item.target)))) syncPath(parent);
    this.tx.phase='committed';
    try { this.store(); }
    catch (cause) { throw blocked('Could not confirm the durable commit decision; reopen to recover',{cause}); }
  }
  abort() {
    for (const parent of new Set(this.tx.items.map(item=>path.dirname(path.join(this.root,item.file))))) {
      this.safe(parent);
      syncPath(parent);
    }
    this.tx.phase='planning';
    this.store();
    this.recover();
  }
  safe(location) {
    if (fs.realpathSync(location)!==location) throw blocked('Project path was redirected: '+location);
  }
  recover() {
    try { this.#recover(); }
    catch (cause) {
      if (cause.code==='RECOVERY_REQUIRED') throw cause;
      throw blocked('Could not finish project recovery: '+cause.message,{cause});
    }
  }
  #recover() {
    if (!fs.existsSync(this.manifest)) return;
    const tx = JSON.parse(fs.readFileSync(this.manifest,'utf8'));
    if (tx.root!==this.root || tx.rootKey!==this.rootKey || key(fs.lstatSync(this.root))!==tx.rootKey ||
        tx.schema!==1 || !/^\.shalr-motion-owner-[\da-f-]{36}$/.test(tx.token) ||
        !['planning','prepared','committed'].includes(tx.phase) || !Array.isArray(tx.items))
      throw blocked('Unrecognized save transaction');
    this.safe(this.root);
    const owner=path.join(this.root,tx.token);
    const ownerStat=fs.lstatSync(owner,{throwIfNoEntry:false});
    if (ownerStat && (!ownerStat.isFile() || ownerStat.size!==0 || (tx.ownerKey && tx.ownerKey!==key(ownerStat))))
      throw blocked('Save owner file was replaced');
    const lockStat=fs.lstatSync(this.lock,{throwIfNoEntry:false});
    if (tx.phase==='prepared' && (!ownerStat || (lockStat && key(lockStat)!==tx.ownerKey))) throw blocked('Save lock was replaced');
    if (tx.phase==='prepared' && !lockStat) fs.linkSync(owner,this.lock);
    const restore = [];
    for (const item of tx.items) {
      const {file,relativeDir} = item;
      if (typeof file!=='string' || path.isAbsolute(file) || file.includes('\\') ||
          file.split('/').some(p=>!p || p==='.' || p==='..') || path.dirname(file)!==path.dirname(relativeDir) ||
          !/^\.shalr-motion-save-[\da-f-]{36}$/.test(path.basename(relativeDir))) throw blocked('Invalid transaction path');
      const target=path.join(this.root,file), dir=path.join(this.root,relativeDir);
      this.safe(path.dirname(target));
      const stagedDir=fs.lstatSync(dir,{throwIfNoEntry:false});
      if (stagedDir && (!stagedDir.isDirectory() || (item.dirKey && key(stagedDir)!==item.dirKey))) throw blocked('Staging directory was replaced');
      if (tx.phase==='prepared') {
        if (item.added) {
          const stat=fs.lstatSync(target,{throwIfNoEntry:false});
          if (!stat) continue;
          this.safe(target);
          if (!stat.isFile() || key(stat)!==item.newKey || hash(fs.readFileSync(target))!==item.newHash)
            throw blocked('External edit during crash recovery: '+file,{file});
          restore.push({target,added:true,newKey:item.newKey,digest:item.newHash});
          continue;
        }
        this.safe(target);
        const record=fs.lstatSync(target);
        if (!record.isFile() || record.nlink!==1) throw blocked('Unsafe recovery target: '+file);
        const digest=hash(fs.readFileSync(target)), id=identity(record);
        if (digest===item.oldHash && (id===item.oldId || id===item.backupId)) continue;
        if (digest!==item.newHash || id!==item.newId) throw blocked('External edit during crash recovery: '+file,{file,backup:path.join(dir,'original')});
        const backup=path.join(dir,'original');
        this.safe(backup);
        if (identity(fs.lstatSync(backup))!==item.backupId || hash(fs.readFileSync(backup))!==item.oldHash)
          throw blocked('Recovery backup changed: '+file,{file,backup});
        restore.push({target,backup,id,digest,backupId:item.backupId,oldHash:item.oldHash});
      }
    }
    for (const item of restore.reverse()) {
      this.safe(item.target);
      if (item.added) {
        if (key(fs.lstatSync(item.target))!==item.newKey || hash(fs.readFileSync(item.target))!==item.digest)
          throw blocked('External edit while removing an interrupted asset promotion');
        fs.unlinkSync(item.target);
        syncPath(path.dirname(item.target));
        continue;
      }
      this.safe(item.backup);
      if (identity(fs.lstatSync(item.target))!==item.id || hash(fs.readFileSync(item.target))!==item.digest ||
          identity(fs.lstatSync(item.backup))!==item.backupId || hash(fs.readFileSync(item.backup))!==item.oldHash)
        throw blocked('External edit while restoring '+item.target);
      fs.renameSync(item.backup,item.target);
      syncPath(path.dirname(item.target));
    }
    if (tx.phase==='prepared') {
      this.tx={...tx,phase:'planning'};
      this.store(); // rollback completed, cleanup can now be interrupted and restarted
    }
    for (const item of tx.items) {
      const dir=path.join(this.root,item.relativeDir);
      if (!fs.existsSync(dir)) continue;
      this.safe(dir);
      for (const [name,expected] of [['original',item.backupId],['next',item.newId]]) {
        const file=path.join(dir,name), st=fs.lstatSync(file,{throwIfNoEntry:false});
        if (!st) continue;
        if (!st.isFile() || st.nlink!==1 ||
            (expected && (item.added ? key(st)!==item.newKey : identity(st)!==expected)))
          throw blocked('Staged file replaced: '+file);
        fs.unlinkSync(file);
      }
      fs.rmdirSync(dir);
      syncPath(path.dirname(dir));
    }
    if (tx.phase!=='committed' && tx.createdAssetDirectory) {
      const dir=path.join(this.root,'assets'), stat=fs.lstatSync(dir,{throwIfNoEntry:false});
      if (stat?.isDirectory() && key(stat)===tx.createdAssetDirectory && fs.readdirSync(dir).length===0)
        fs.rmdirSync(dir);
    }
    if (key(fs.lstatSync(this.lock,{throwIfNoEntry:false}))===tx.ownerKey && tx.ownerKey) fs.unlinkSync(this.lock);
    if (ownerStat) fs.unlinkSync(owner);
    syncPath(this.root);
    fs.unlinkSync(this.manifest);
    syncPath(this.home);
  }
}

module.exports = {SaveJournal};
