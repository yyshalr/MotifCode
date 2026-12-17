#!/usr/bin/env node

import { readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';

const runtimeFile = process.env.MOTIF_MCP_RUNTIME_FILE
  || join(homedir(), 'Library', 'Application Support', 'MotifCode', 'mcp-runtime.json');
const offMessage = "Motif Code MCP is turned off. Enable it in Motif Code's top toolbar.";
let runtime;
let sessionId;

function write(message) {
  process.stdout.write(JSON.stringify(message) + '\n');
}

function writeError(message, code, detail) {
  const responseFor = (request) => {
    if (request?.id === undefined) return undefined;
    return { jsonrpc: '2.0', id: request.id, error: { code, message: detail } };
  };
  if (Array.isArray(message)) {
    const responses = message.map(responseFor).filter(Boolean);
    if (responses.length) write(responses);
  } else {
    const response = responseFor(message);
    if (response) write(response);
  }
}

async function readRuntime() {
  const descriptor = JSON.parse(await readFile(runtimeFile, 'utf8'));
  const url = new URL(descriptor.url);
  if (url.protocol !== 'http:' || url.hostname !== '127.0.0.1' || !url.port
      || url.pathname !== '/mcp' || url.username || url.password || url.search || url.hash
      || !/^[0-9a-f]{64}$/.test(descriptor.token)) {
    throw new Error('Invalid local MCP runtime descriptor.');
  }
  return { url: url.href, token: descriptor.token };
}

function sessionHeaders() {
  return {
    Authorization: 'Bearer ' + runtime.token,
    ...(sessionId && { 'Mcp-Session-Id': sessionId }),
  };
}

const input = createInterface({ input: process.stdin, crlfDelay: Infinity });
for await (const line of input) {
  if (!line.trim()) continue;
  let message;
  try {
    message = JSON.parse(line);
  } catch {
    write({ jsonrpc: '2.0', id: null, error: { code: -32700, message: 'Parse error' } });
    continue;
  }

  let next;
  try {
    next = await readRuntime();
  } catch {
    runtime = undefined;
    sessionId = undefined;
    writeError(message, -32000, offMessage);
    continue;
  }
  if (runtime?.url !== next.url || runtime?.token !== next.token) sessionId = undefined;
  runtime = next;

  try {
    const response = await fetch(runtime.url, {
      method: 'POST',
      redirect: 'error',
      headers: {
        ...sessionHeaders(),
        Accept: 'application/json, text/event-stream',
        'Content-Type': 'application/json',
      },
      body: line,
    });
    sessionId = response.headers.get('Mcp-Session-Id') || sessionId;
    if (response.status === 202 || response.status === 204) continue;
    if (response.headers.get('Content-Type')?.startsWith('application/json')) {
      write(await response.json());
      continue;
    }
    await response.arrayBuffer();
    if (response.status === 404) sessionId = undefined;
    writeError(message, -32000, 'Motif Code MCP responded with HTTP ' + response.status + '.');
  } catch (error) {
    const detail = error.cause?.code === 'ECONNREFUSED' ? offMessage : 'Could not reach Motif Code MCP.';
    writeError(message, -32000, detail);
  }
}

if (runtime && sessionId) {
  try {
    await fetch(runtime.url, {
      method: 'DELETE',
      redirect: 'error',
      headers: sessionHeaders(),
      signal: AbortSignal.timeout(1000),
    });
  } catch {
    // The app may have stopped before stdin closed.
  }
}
