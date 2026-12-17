'use strict';

// Usage: node Tests/Runtime/PackagedTimelineProbe.cjs dist/MotifCode.app
// Isolated native processes, their bundled stdio client and an ordinary
// ESM consumer. Never connect to a running editor or use its project metadata.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {spawn} = require('node:child_process');
const {once} = require('node:events');
const {createInterface} = require('node:readline');
const {setTimeout: wait} = require('node:timers/promises');
const {pathToFileURL} = require('node:url');

const original = `export const duration = 12;
export function frameSVG(seconds) {
  const height = 300 + Math.sin(seconds * 3) * 20;
  return \`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 640 480">
    <rect id="flag" x="\${seconds>=2 && seconds<2.0001 ? 20.00001 : 20}" y="\${height}" width="8" height="9"/>
    <circle id="peer" cx="140" cy="250" r="25"/>
  </svg>\`;
}
`;
const stops = [[0, 0], [1, -10], [2, -20], [3, -30], [3.0001, -30.00001], [3.0002, -30]]
  .map(([time, y]) => ({time, value: `translate(0 ${y})`}));

async function stop(child) {
  if (!child || !child.pid || child.exitCode !== null || child.signalCode !== null) return;
  const exited = once(child, 'exit');
  child.kill();
  const timer = setTimeout(() => child.kill('SIGKILL'), 5000);
  try { await exited; } finally { clearTimeout(timer); }
}

async function session(contents, project, inspect) {
  const home = fs.mkdtempSync(path.join(path.dirname(project), 'home-'));
  const runtime = path.join(home, 'Library/Application Support/MotifCode/mcp-runtime.json');
  const options = {cwd: home, env: {PATH: process.env.PATH, HOME: home, CFFIXED_USER_HOME: home,
    TMPDIR: home + '/', MOTIF_MCP_RUNTIME_FILE: runtime}};
  const host = spawn(path.join(contents, 'MacOS/MotifCode'), [
    '--headless-mcp-host', '--enable-mcp', '--mcp-port', '0', '--open-project', project
  ], {...options, stdio: ['ignore', 'pipe', 'ignore']});
  let listeners = 0, client;
  createInterface({input: host.stdout}).on('line', line => {
    if (line.startsWith('MOTIF_MCP_READY ')) listeners++;
  });
  try {
    for (let i = 0; i < 200 && !fs.existsSync(runtime); i++) {
      assert.equal(host.exitCode, null, 'Headless host exited during startup');
      await wait(100);
    }
    assert.equal(JSON.parse(fs.readFileSync(runtime)).pid, host.pid);
    client = spawn(process.execPath, [path.join(contents, 'Resources/mcp/motif-mcp-stdio.mjs')], options);
    client.stderr.resume();
    const responses = createInterface({input: client.stdout})[Symbol.asyncIterator]();
    let serial = 0;
    async function rpc(method, params, notify = false) {
      const id = notify ? undefined : ++serial;
      client.stdin.write(JSON.stringify({jsonrpc: '2.0', id, method, params}) + '\n');
      if (notify) return;
      const timer = setTimeout(() => client.kill(), 45000);
      try {
        const line = await responses.next();
        assert.ok(!line.done, `No reply to ${params.name ?? method}`);
        const response = JSON.parse(line.value);
        assert.equal(response.id, id);
        assert.ok(!response.error, response.error?.message);
        return response.result;
      } finally { clearTimeout(timer); }
    }
    await rpc('initialize', {protocolVersion: '2025-03-26', capabilities: {},
      clientInfo: {name: 'packaged-timeline-probe', version: '1'}});
    await rpc('notifications/initialized', {}, true);
    const {tools} = await rpc('tools/list', {});
    assert.ok(tools.some(tool => tool.name === 'motif_calculate_expression'));
    async function call(name, args = {}) {
      const result = await rpc('tools/call', {name: 'motif_' + name, arguments: args});
      const text = result.content[0].text;
      assert.ok(!result.isError, `${name} ${args.action ?? ''}: ${text.slice(-400)}`);
      return JSON.parse(text);
    }
    const timeline = (action = 'get', args = {}) => call('timeline_control', {action, ...args});
    async function edit(action, id, options) {
      const args = {placementIds: [id], ...options};
      const {digest} = await timeline(action, {...args, dryRun: true});
      assert.ok(digest);
      const result = await timeline(action, {...args, planDigest: digest});
      assert.ok(result.applied && result.stageReady, action);
      assert.equal(result.decision.digest, digest);
      return result.placements;
    }
    for (let i = 0; i < 100; i++) {
      const state = await timeline();
      if (state.frameCurrent && state.placements?.length) {
        await inspect({call, timeline, edit, clips: state.placements});
        assert.equal(listeners, 1, 'A headless process must start exactly one listener');
        return;
      }
      await wait(150);
    }
    assert.fail('No current frame with a placement');
  } finally {
    await stop(client);
    await stop(host);
  }
}

async function checkKeys(call) {
  const {realTrackCount, tracks} = await call('list_animations');
  assert.equal(realTrackCount, 1);
  const track = tracks.find(track => track.isRealKeyframeTrack && track.instanceId === 'flag');
  assert.ok(track?.editable);
  assert.deepEqual(track.keyframes.map(({time, value}) => ({time, value})), stops);
}

async function inspectBase(call, expected) {
  const flag = (await call('get_layers', {flat: true})).layers.find(layer => layer.id === 'flag');
  const layerId = flag.permanentId ?? flag.id;
  const field = (await call('inspect_properties', {layerId})).find(p => p.propertyKey === 'y');
  const base = field.confirmedParams.find(param => param.rawExpression === expected);
  assert.ok(base, `Expected base ${expected}, got ${field.expressionText}`);
  const {file, start, end} = base.sourceLocation;
  const target = {layerId, propertyKey: 'y'};
  return {layerId, field, base, target, edit: {file, start, end, ...target, expected}};
}

async function standalone(source, shift) {
  const {frameSVG} = await import(pathToFileURL(source).href + '?shift=' + shift);
  // Sample the narrow authored pulse and the hand-written bump explicitly.
  // Frame-rate sampling alone would miss both.
  const times = new Set([...Array.from({length: 721}, (_, i) => i / 60),
    3.99999, 5.99999, 6.00005, 6.00011, 6.99999, 7 + shift - 0.00001,
    7 + shift + 0.0001, 7 + shift + 0.0002, 10 + shift - 0.00001]);
  for (const t of times) {
    const svg = frameSVG(t);
    assert.ok(svg.includes('<circle id="peer" cx="140" cy="250" r="25"/>'), `peer at ${t}`);
    const flags = svg.match(/<rect id="flag"[^>]*>/g) ?? [];
    const right = t >= 7 + shift && t < 10 + shift;
    assert.equal(flags.length, Number((t >= 4 && t < 7) || right), `visibility at ${t}`);
    if (!flags.length) continue;
    const local = t - (right ? 4 + shift : 4);
    const x = local >= 2 && local < 2.0001 ? 20.00001 : 20;
    assert.ok(flags[0].includes(`x="${x}" y="${270 + Math.sin(local * 3) * 20}"`), `phase at ${t}`);
    for (const stop of stops) {
      if (t === stop.time + (right ? 4 + shift : 4)) {
        assert.ok(flags[0].includes(`transform="${stop.value}"`), `adjustment at ${t}`);
      }
    }
  }
  console.log(`PASS ${times.size} standalone instants, right segment shifted by ${shift}s`);
  return frameSVG;
}

async function main() {
  assert.ok(process.argv[2], 'Supply a built MotifCode.app');
  const contents = path.resolve(process.argv[2], 'Contents');
  fs.accessSync(path.join(contents, 'MacOS/MotifCode'), fs.constants.X_OK);
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'motif-timeline-'));
  const project = path.join(root, 'sample');
  const source = path.join(project, 'scene.js');
  const metadata = path.join(project, '.motif');
  const bounds = clips => clips.map(({start, end}) => [start, end]).sort(([a], [b]) => a - b);
  try {
    fs.mkdirSync(project);
    fs.writeFileSync(source, original);
    await session(contents, project, async ({call, timeline, edit, clips}) => {
      assert.equal(clips.length, 1);
      const {id} = clips[0];
      await timeline('seek', {time: 2});
      const {layerId, field, base, target, edit: operand} = await inspectBase(call, '300');
      const trial = await call('calculate_expression', {...target,
        expected: field.expressionText, values: {[base.id]: 270}});
      assert.ok(Math.abs(trial.value - 270 - 20 * Math.sin(6)) < 1e-8);
      assert.equal(trial.samples.length, 129);
      assert.equal((await call('history')).canUndo, false);
      assert.equal((await call('list_animations')).realTrackCount, 0);
      assert.ok((await call('edit_expression', {...operand, replacement: '270'})).applied);
      for (const stop of stops) {
        assert.ok((await call('edit_keyframe', {action: 'upsert', layerId,
          propertyKey: 'transform', ...stop})).applied);
      }
      await checkKeys(call);
      await edit('trimEnd', id, {time: 6});
      await edit('move', id, {delta: 2});
      await edit('trimStart', id, {time: 3});
      await edit('trimStart', id, {time: 2});
      const stretched = await edit('stretch', id, {time: 10});
      assert.equal(stretched[0].clock.rate, 0.75);
      await edit('stretchStart', id, {time: 4});
      const split = await edit('split', id, {time: 7});
      assert.deepEqual(bounds(split), [[4, 7], [7, 10]]);
      assert.ok((await call('history', {action: 'undo'})).applied);
      assert.deepEqual(bounds((await timeline()).placements), [[4, 10]]);
      assert.ok((await call('history', {action: 'redo'})).applied);
      assert.deepEqual(bounds((await timeline()).placements), bounds(split));
      assert.equal(fs.readFileSync(source, 'utf8'), original);
      assert.ok((await call('save_project')).saved);
    });
    const saved = fs.readFileSync(source, 'utf8');
    assert.ok(saved.includes('270 + Math.sin(seconds * 3) * 20'));
    if (fs.existsSync(metadata)) fs.renameSync(metadata, path.join(root, 'first'));
    await standalone(source, 0);
    await session(contents, project, async ({call, timeline, edit, clips}) => {
      assert.deepEqual(bounds(clips), [[4, 7], [7, 10]]);
      await timeline('seek', {time: 7.5});
      await checkKeys(call);
      const right = clips.find(p => p.start === 7);
      assert.deepEqual(bounds(await edit('move', right.id, {delta: 1})), [[4, 7], [8, 11]]);
      assert.equal(fs.readFileSync(source, 'utf8'), saved);
      assert.ok((await call('save_project')).saved);
    });
    if (fs.existsSync(metadata)) fs.renameSync(metadata, path.join(root, 'second'));
    const moved = await standalone(source, 1);
    const splitSource = fs.readFileSync(source, 'utf8');
    // Initially both halves carry the same authored ID and stop IDs. The
    // active consumer must determine which copy receives each subsequent edit.
    await session(contents, project, async ({call, timeline}) => {
      await timeline('seek', {time: 8.5});
      const right = await inspectBase(call, '270');
      assert.ok((await call('edit_expression', {...right.edit, replacement: '290'})).applied);
      const {layerId} = await inspectBase(call, '290');
      assert.ok((await call('edit_keyframe', {action: 'upsert', layerId, propertyKey: 'transform',
        time: 9.25, value: 'translate(0 -44)'})).applied);
      assert.equal((await call('list_animations')).tracks[0].keyframeCount, 7);
      await timeline('seek', {time: 5});
      await inspectBase(call, '270');
      await checkKeys(call);
      assert.equal(fs.readFileSync(source, 'utf8'), splitSource);
      assert.ok((await call('save_project')).saved);
    });
    if (fs.existsSync(metadata)) fs.renameSync(metadata, path.join(root, 'third'));
    const {frameSVG} = await import(pathToFileURL(source).href + '?rightEdit');
    for (let frame = 0; frame <= 720; frame++) {
      const t = frame / 60;
      if (t < 8 || t >= 11) assert.equal(frameSVG(t), moved(t), `unselected frame ${frame}`);
      else assert.ok(frameSVG(t).includes(` y="${290 + Math.sin((t - 5) * 3) * 20}"`));
    }
    assert.ok(frameSVG(9.25).includes('transform="translate(0 -44)"'));
    console.log('PASS independent expression and keyframe after split, 721 instants');
  } finally {
    fs.rmSync(root, {recursive: true, force: true});
  }
}

main().catch(error => { console.error(error); process.exitCode = 1; });
