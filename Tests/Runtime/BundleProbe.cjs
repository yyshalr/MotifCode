'use strict';

// Usage: node Tests/Runtime/BundleProbe.cjs path/to/MotifCode.app [other.app]
// The parent compares the entire embedded tree. The child runs the bundled
// bridge outside the checkout and reports the modules loaded by its real entry.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {createHash} = require('node:crypto');
const {spawnSync} = require('node:child_process');

if (require.main === module) {
  assert.ok(process.argv.length > 2, 'Supply a built MotifCode.app');
  for (const app of process.argv.slice(2)) verify(path.resolve(app, 'Contents/Resources'));
} else {
  process.once('exit', () => {
    const modules = Object.keys(require.cache).filter(file => file !== __filename);
    fs.writeFileSync(3, JSON.stringify(modules));
  });
}

function digest(bytes) {
  return createHash('sha256').update(bytes).digest('hex');
}

function manifest(root, folders, files = []) {
  const entries = [];
  function add(relative) {
    const absolute = path.join(root, relative);
    const stat = fs.lstatSync(absolute);
    if (stat.isDirectory()) {
      for (const child of fs.readdirSync(absolute)) {
        if (child !== '.DS_Store') add(path.join(relative, child));
      }
    } else {
      assert.ok(stat.isFile(), relative + ' must be an ordinary file');
      entries.push([relative, digest(fs.readFileSync(absolute))]);
    }
  }
  for (const entry of folders.concat(files)) add(entry);
  return entries.sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0);
}

function verify(resources) {
  const tools = path.resolve(__dirname, '../../Tools');
  const checkout = path.join(tools, 'source-bridge');
  const bundle = path.join(resources, 'source-bridge');
  const {packages} = JSON.parse(fs.readFileSync(path.join(checkout, 'runtime/package-lock.json')));
  const dependencies = Object.keys(packages).filter(id => id && !packages[id].dev);
  for (const id of dependencies) {
    const spec = JSON.parse(fs.readFileSync(path.join(bundle, 'runtime', id, 'package.json')));
    assert.equal(spec.version, packages[id].version, id);
  }
  const expected = manifest(checkout,
    ['runtime/engine', 'runtime/poc', ...dependencies.map(id => 'runtime/' + id)],
    fs.readdirSync(checkout).filter(file => file.endsWith('.cjs')));
  const embedded = manifest(bundle, fs.readdirSync(bundle));
  assert.deepEqual(embedded, expected, 'Bridge file list or SHA-256 mismatch');
  const client = manifest(path.join(resources, 'mcp'), fs.readdirSync(path.join(resources, 'mcp')));
  assert.deepEqual(client, manifest(tools, [], ['motif-mcp-stdio.mjs']), 'MCP client mismatch');

  // Load lazy source translators through their production commands as
  // well as checking boot. Do not excuse unaccounted files by name.
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), 'motif-bundle-'));
  const root = path.join(scratch,'project');
  const requests = [
    ['ping',{}],['project.open',{path:root,appData:path.join(scratch,'account')}],
    ['asset.catalog',{}],['animation.inspect',{}],['project.traceDraft',{}]
  ];
  let child;
  try {
    fs.mkdirSync(root);
    fs.writeFileSync(path.join(root,'index.html'),'<!doctype html><svg><circle r="24"/></svg>');
    child = spawnSync(process.execPath, ['--require', __filename, path.join(bundle, 'bridge.cjs')], {
      cwd: resources, env: {PATH:process.env.PATH,HOME:scratch,TMPDIR:scratch}, stdio: ['pipe','pipe','pipe','pipe'],
      input: requests.map(([method,params],id)=>JSON.stringify({id,method,params})+'\n').join(''), encoding:'utf8'
    });
  } finally {
    fs.rmSync(scratch,{recursive:true,force:true});
  }
  assert.equal(child.status,0,child.error?.message || child.stderr);
  const replies=child.stdout.trim().split('\n').map(line=>JSON.parse(line));
  assert.equal(replies.length,requests.length);
  for (const [id,reply] of replies.entries()) {
    assert.equal(reply.id,id);
    assert.ok(!reply.error,requests[id][0]+' failed: '+JSON.stringify(reply.error));
  }
  const [{result},opened,catalog,animation,trace]=replies;
  assert.equal(result.ok,true);
  assert.equal(opened.result.entry,'index.html');
  assert.ok(catalog.result.items.some(item=>item.path==='index.html'));
  assert.deepEqual(animation.result.tracks,[]);
  assert.equal(trace.result.entry,opened.result.entry);
  assert.ok(trace.result.files['index.html'].includes(trace.result.attribute));
  const real = fs.realpathSync(bundle);
  assert.equal(fs.realpathSync(result.engineRoot), path.join(real, 'runtime'));
  const names = new Set(embedded.map(([file]) => file));
  const loaded = new Set(JSON.parse(child.output[3]).map(file => path.relative(real, file)));
  for (const file of loaded) assert.ok(names.has(file), 'Loaded outside bundle: ' + file);
  for (const file of names) {
    if (file.endsWith('.cjs') && !file.includes('/node_modules/')) {
      assert.ok(loaded.has(file), 'Unaccounted packaged module: ' + file);
    }
  }
  for (const id of dependencies) {
    assert.ok([...loaded].some(file => file.startsWith('runtime/' + id + '/')), 'Unused package: ' + id);
  }
  console.log(JSON.stringify({engineRoot: result.engineRoot, node: result.nodeVersion,
    files: embedded.length, packages: dependencies.length, loaded: loaded.size,
    manifestSHA256: digest(JSON.stringify(embedded)), clientSHA256: client[0][1]}));
}
