// SPDX-License-Identifier: AGPL-3.0-only
//
// Behavioral tests for the sandbox MCP server. They run the real stdio process because the failures worth pinning here
// (bounded reads, process-tree timeout, concurrent replies, option-shaped package names) live at the process boundary.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdtemp, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';
import path from 'node:path';

const SERVER = path.join(path.dirname(fileURLToPath(import.meta.url)), 'server.mjs');

function startClient(t) {
  const child = spawn(process.execPath, [SERVER], { stdio: ['pipe', 'pipe', 'pipe'] });
  const waiters = new Map();
  const received = [];
  let buffer = '';
  let nextId = 1;
  child.stdout.setEncoding('utf8');
  child.stdout.on('data', (chunk) => {
    buffer += chunk;
    let end;
    while ((end = buffer.indexOf('\n')) >= 0) {
      const line = buffer.slice(0, end);
      buffer = buffer.slice(end + 1);
      if (!line.trim()) continue;
      const msg = JSON.parse(line);
      received.push(msg);
      const waiter = waiters.get(msg.id);
      if (waiter) {
        waiters.delete(msg.id);
        waiter(msg);
      }
    }
  });
  t.after(() => {
    if (child.exitCode === null && child.signalCode === null) child.kill('SIGKILL');
  });
  return {
    child,
    send(message) {
      child.stdin.write(`${JSON.stringify(message)}\n`);
    },
    request(method, params, id = nextId++) {
      child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`);
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error(`no reply for ${method} (id ${id})`)), 5000);
        waiters.set(id, (message) => {
          clearTimeout(timer);
          resolve(message);
        });
      });
    },
    async close() {
      child.stdin.end();
      if (child.exitCode !== null || child.signalCode !== null) return;
      await new Promise((resolve) => child.once('exit', resolve));
    },
    received,
  };
}

test('initialize and tools/list follow the JSON-RPC handshake', async (t) => {
  const client = startClient(t);
  const init = await client.request('initialize', { protocolVersion: '2024-11-05', capabilities: {} });
  assert.equal(init.result.serverInfo.name, 'linux-sandbox');
  client.send({ jsonrpc: '2.0', method: 'notifications/initialized' });
  const list = await client.request('tools/list', {});
  assert.deepEqual(list.result.tools.map((tool) => tool.name).sort(),
    ['sb_info', 'sb_ls', 'sb_pkg', 'sb_read', 'sb_run', 'sb_write']);
  await client.close();
});

test('sb_read caps the read before loading a file into memory', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-read-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const file = path.join(dir, 'large.txt');
  await writeFile(file, 'x'.repeat(200 * 1024));
  const client = startClient(t);
  const reply = await client.request('tools/call', {
    name: 'sb_read',
    arguments: { path: file, maxBytes: 10 * 1024 * 1024 },
  });
  const text = reply.result.content[0].text;
  assert.match(text, /truncated at 65536 bytes/);
  assert.ok(text.length < 66 * 1024, `returned ${text.length} chars`);
  await client.close();
});

test('sb_pkg refuses option-shaped names before invoking a package manager', async (t) => {
  const client = startClient(t);
  const reply = await client.request('tools/call', {
    name: 'sb_pkg',
    arguments: { manager: 'pacman', action: 'install', names: ['--help'] },
  });
  assert.equal(reply.result.isError, true);
  assert.match(reply.result.content[0].text, /invalid package name/);
  await client.close();
});

test('a timed-out command kills its whole process group promptly', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-run-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const client = startClient(t);
  const started = Date.now();
  const reply = await client.request('tools/call', {
    name: 'sb_run',
    arguments: { command: 'sleep 30 & sleep 30', cwd: dir, timeoutMs: 150 },
  });
  assert.equal(reply.result.isError, true);
  assert.match(reply.result.content[0].text, /timed out/);
  assert.ok(Date.now() - started < 3000, 'the background child kept the streams open past the timeout');
  await client.close();
});

test('a short request is answered while a long command is still running', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-concurrent-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const client = startClient(t);
  const order = [];
  const slow = client.request('tools/call', {
    name: 'sb_run',
    arguments: { command: 'sleep 0.8', cwd: dir, timeoutMs: 5000 },
  }, 101).then(() => order.push('slow'));
  const fast = client.request('ping', {}, 102).then(() => order.push('ping'));
  await Promise.all([slow, fast]);
  assert.deepEqual(order, ['ping', 'slow']);
  await client.close();
});

test('stdin EOF terminates an in-flight command instead of leaving it detached', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-eof-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const client = startClient(t);
  client.send({
    jsonrpc: '2.0', id: 201, method: 'tools/call',
    params: { name: 'sb_run', arguments: { command: 'sleep 30', cwd: dir, timeoutMs: 30000 } },
  });
  await new Promise((resolve) => setTimeout(resolve, 150));
  const started = Date.now();
  await client.close();
  assert.ok(Date.now() - started < 2500, 'server waited for the command after its client disconnected');
});
