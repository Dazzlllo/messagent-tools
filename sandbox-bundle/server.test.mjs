// SPDX-License-Identifier: AGPL-3.0-only
//
// Behavioral tests for the sandbox MCP server. They run the real stdio process because the failures worth pinning here
// (bounded reads, process-tree timeout, concurrent replies, option-shaped package names) live at the process boundary.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { stat } from 'node:fs/promises';
import { mkdtemp, writeFile, readFile, rm, mkdir } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';
import path from 'node:path';

const SERVER = path.join(path.dirname(fileURLToPath(import.meta.url)), 'server.mjs');

function startClient(t, env = process.env, argv = [SERVER]) {
  const child = spawn(process.execPath, argv, { stdio: ['pipe', 'pipe', 'pipe'], env });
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
    ['sb_info', 'sb_job', 'sb_ls', 'sb_pkg', 'sb_read', 'sb_run', 'sb_write']);
  await client.close();
});

test('the server source runs through node --input-type=module -e', async (t) => {
  const source = await readFile(SERVER, 'utf8');
  const client = startClient(t, { ...process.env, SB_SERVER_CODE: source }, ['--input-type=module', '-e', source]);
  const init = await client.request('initialize', { protocolVersion: '2024-11-05', capabilities: {} });
  assert.equal(init.result.serverInfo.name, 'linux-sandbox');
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

test('sb_read refuses binary data instead of flooding the transcript', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-binary-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const file = path.join(dir, 'blob.bin');
  await writeFile(file, Buffer.from(Array.from({ length: 4096 }, (_, i) => i & 0xff)));
  const client = startClient(t);
  const reply = await client.request('tools/call', {
    name: 'sb_read',
    arguments: { path: file },
  });
  const text = reply.result.content[0].text;
  assert.match(text, /binary file:/);
  assert.ok(text.length < 512, `returned ${text.length} chars for binary data`);
  await client.close();
});

test('sb_read does not report a text file as binary when the cap splits a character', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-read-utf8-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const file = path.join(dir, 'cjk.txt');
  const original = '\u4e2d'.repeat(30000);
  await writeFile(file, original);
  const client = startClient(t);
  const reply = await client.request('tools/call', {
    name: 'sb_read',
    arguments: { path: file, maxBytes: 10 },
  });
  const text = reply.result.content[0].text;
  assert.equal(reply.result.isError, false);
  assert.match(text, /truncated at 10 bytes/);
  assert.equal(text.split('\n…truncated at')[0], '\u4e2d\u4e2d\u4e2d');
  assert.doesNotMatch(text, /\uFFFD/);
  await client.close();
});

test('the request session id selects a private HOME and XDG dirs, and arguments cannot spoof it', async (t) => {
  const base = await mkdtemp(path.join(tmpdir(), 'sb-home-'));
  t.after(() => rm(base, { recursive: true, force: true }));
  const homes = path.join(base, 'homes');
  const shared = path.join(base, 'shared');
  const env = { ...process.env, SB_HOME_ROOT: homes, SB_PROJECT: base, HOME: shared };
  const client = startClient(t, env);
  await client.request('initialize', { protocolVersion: '2024-11-05', capabilities: {} });
  client.send({ jsonrpc: '2.0', method: 'notifications/initialized' });

  const command = 'printf "%s\\n%s\\n%s\\n%s\\n%s\\n" "$HOME" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"';
  const first = await client.request('tools/call', {
    name: 'sb_run',
    arguments: { command, __messagent_session: 'spoofed' },
    _meta: { 'ai.opencode/sessionID': 'ses_first' },
  });
  assert.equal(first.result.isError, false);
  const lines = first.result.content[0].text.split('\n');
  assert.equal(lines[1], path.join(homes, 'ses_first'));
  assert.equal(lines[2], path.join(homes, 'ses_first', '.config'));
  assert.equal(lines[3], path.join(homes, 'ses_first', '.cache'));
  assert.equal(lines[4], path.join(homes, 'ses_first', '.local', 'share'));
  assert.equal(lines[5], path.join(homes, 'ses_first', '.local', 'state'));
  assert.equal((await stat(path.join(homes, 'ses_first', '.config'))).isDirectory(), true);

  const second = await client.request('tools/call', {
    name: 'sb_run',
    arguments: { command: 'printf "%s" "$HOME"' },
    _meta: { 'ai.opencode/sessionID': 'ses_second' },
  });
  assert.equal(second.result.content[0].text.split('\n')[1], path.join(homes, 'ses_second'));

  const fallback = await client.request('tools/call', {
    name: 'sb_run',
    arguments: { command: 'printf "%s" "$HOME"' },
  });
  assert.equal(fallback.result.content[0].text.split('\n')[1], shared);

  const invalid = await client.request('tools/call', {
    name: 'sb_run',
    arguments: { command: 'printf "%s" "$HOME"' },
    _meta: { 'ai.opencode/sessionID': '../escape' },
  });
  assert.equal(invalid.result.content[0].text.split('\n')[1], shared);
  await assert.rejects(stat(path.join(homes, '..', 'escape')));
  await client.close();
});

test('sb_run clamps long output by UTF-8 bytes without splitting characters', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-run-utf8-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const client = startClient(t);
  const reply = await client.request('tools/call', {
    name: 'sb_run',
    arguments: { command: `printf '\u4e2d🦀%.0s' {1..20000}`, cwd: dir, timeoutMs: 10000 },
  });
  const text = reply.result.content[0].text;
  assert.equal(reply.result.isError, false);
  assert.match(text, /line\(s\) omitted/);
  assert.ok(Buffer.byteLength(text, 'utf8') < 96 * 1024, `returned ${Buffer.byteLength(text, 'utf8')} bytes`);
  assert.doesNotMatch(text, /\uFFFD/);
  if (typeof text.isWellFormed === 'function') assert.ok(text.isWellFormed());
  await client.close();
});

test('sb_pkg clamps package-manager output by UTF-8 bytes', async (t) => {
  const bin = await mkdtemp(path.join(tmpdir(), 'sb-pkg-utf8-'));
  t.after(() => rm(bin, { recursive: true, force: true }));
  const fake = path.join(bin, 'pacman');
  await writeFile(fake, "#!/bin/bash\nprintf '\u4e2d🦀%.0s' {1..20000}\n", { mode: 0o755 });
  const client = startClient(t, { ...process.env, PATH: `${bin}:${process.env.PATH || ''}` });
  const reply = await client.request('tools/call', {
    name: 'sb_pkg',
    arguments: { manager: 'pacman', action: 'list' },
  });
  const text = reply.result.content[0].text;
  assert.equal(reply.result.isError, false);
  assert.match(text, /line\(s\) omitted/);
  assert.ok(Buffer.byteLength(text, 'utf8') < 96 * 1024, `returned ${Buffer.byteLength(text, 'utf8')} bytes`);
  assert.doesNotMatch(text, /\uFFFD/);
  if (typeof text.isWellFormed === 'function') assert.ok(text.isWellFormed());
  await client.close();
});

test('sb_pkg initializes a missing pacman keyring once and installs with a full upgrade', async (t) => {
  const bin = await mkdtemp(path.join(tmpdir(), 'sb-pkg-keyring-'));
  t.after(() => rm(bin, { recursive: true, force: true }));
  const keyring = path.join(bin, 'keyring');
  const log = path.join(bin, 'calls');
  await writeFile(path.join(bin, 'pacman-key'), `#!/bin/bash\nprintf 'pacman-key %s\\n' "$*" >> '${log}'\n`, { mode: 0o755 });
  await writeFile(path.join(bin, 'pacman'), `#!/bin/bash\nprintf 'pacman %s\\n' "$*" >> '${log}'\nexit 0\n`, { mode: 0o755 });
  const env = { ...process.env, PATH: `${bin}:${process.env.PATH || ''}`, MESSAGENT_PACMAN_KEYRING: keyring };
  const client = startClient(t, env);
  for (let i = 0; i < 2; i++) {
    const reply = await client.request('tools/call', {
      name: 'sb_pkg',
      arguments: { manager: 'pacman', action: 'install', names: ['tree'] },
    });
    assert.equal(reply.result.isError, false);
  }
  assert.equal((await readFile(log, 'utf8')).trim().split('\n').join('|'),
    'pacman-key --init|pacman-key --populate archlinuxarm|pacman -Syu --needed --noconfirm tree|pacman -Syu --needed --noconfirm tree');
  await stat(path.join(keyring, '.messagent-populated'));
  await client.close();
});

test('sb_pkg refreshes the apt database before an install', async (t) => {
  const bin = await mkdtemp(path.join(tmpdir(), 'sb-pkg-apt-'));
  t.after(() => rm(bin, { recursive: true, force: true }));
  const log = path.join(bin, 'calls');
  await writeFile(path.join(bin, 'apt-get'), `#!/bin/bash\nprintf 'apt-get %s\\n' \"$*\" >> '${log}'\nexit 0\n`, { mode: 0o755 });
  const env = { ...process.env, PATH: `${bin}:${process.env.PATH || ''}` };
  const client = startClient(t, env);
  const reply = await client.request('tools/call', {
    name: 'sb_pkg',
    arguments: { manager: 'apt', action: 'install', names: ['git'] },
  });
  assert.equal(reply.result.isError, false);
  assert.equal((await readFile(log, 'utf8')).trim().split('\n').join('|'),
    'apt-get update|apt-get install -y git');
  await client.close();
});

test('sb_pkg follows the rootfs metadata when no manager is named', async (t) => {
  const root = await mkdtemp(path.join(tmpdir(), 'sb-pkg-meta-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const prefix = path.join(root, 'rootfs');
  await mkdir(path.join(prefix, 'etc/messagent'), { recursive: true });
  await writeFile(path.join(prefix, 'etc/messagent/rootfs.json'),
    JSON.stringify({ distro: 'debian', packageManager: 'apt' }));
  const bin = path.join(root, 'bin');
  await mkdir(bin);
  const log = path.join(bin, 'calls');
  await writeFile(path.join(bin, 'dpkg'), `#!/bin/bash\nprintf 'dpkg %s\\n' "$*" >> '${log}'\nexit 0\n`, { mode: 0o755 });
  await writeFile(path.join(bin, 'pacman'), `#!/bin/bash\nprintf 'pacman %s\\n' "$*" >> '${log}'\nexit 0\n`, { mode: 0o755 });
  const env = {
    ...process.env,
    PATH: `${bin}:${process.env.PATH || ''}`,
    MESSAGENT_ROOTFS_PREFIX: prefix,
  };
  const client = startClient(t, env);
  const reply = await client.request('tools/call', {
    name: 'sb_pkg',
    arguments: { action: 'list' },
  });
  assert.equal(reply.result.isError, false);
  assert.equal((await readFile(log, 'utf8')).trim(), 'dpkg -l');
  await client.close();
});

test('sb_pkg identifies an apt rootfs from the tree when the metadata is gone', async (t) => {
  const root = await mkdtemp(path.join(tmpdir(), 'sb-pkg-tree-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const prefix = path.join(root, 'rootfs');
  await mkdir(path.join(prefix, 'usr/bin'), { recursive: true });
  await writeFile(path.join(prefix, 'usr/bin/apt-get'), '#!/bin/sh\n', { mode: 0o755 });
  const bin = path.join(root, 'bin');
  await mkdir(bin);
  const log = path.join(bin, 'calls');
  await writeFile(path.join(bin, 'dpkg'), `#!/bin/bash\nprintf 'dpkg %s\\n' "$*" >> '${log}'\nexit 0\n`, { mode: 0o755 });
  const env = {
    ...process.env,
    PATH: `${bin}:${process.env.PATH || ''}`,
    MESSAGENT_ROOTFS_PREFIX: prefix,
  };
  const client = startClient(t, env);
  const reply = await client.request('tools/call', {
    name: 'sb_pkg',
    arguments: { action: 'list' },
  });
  assert.equal(reply.result.isError, false);
  assert.equal((await readFile(log, 'utf8')).trim(), 'dpkg -l');
  await client.close();
});

test('sb_info reports the distribution, package manager and tools it found', async (t) => {
  const root = await mkdtemp(path.join(tmpdir(), 'sb-info-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const prefix = path.join(root, 'rootfs');
  await mkdir(path.join(prefix, 'etc/messagent'), { recursive: true });
  await writeFile(path.join(prefix, 'etc/messagent/rootfs.json'), JSON.stringify({
    distro: 'debian', distroVersion: '13', suite: 'trixie', packageManager: 'apt',
  }));
  await mkdir(path.join(prefix, 'usr/bin'), { recursive: true });
  await writeFile(path.join(prefix, 'usr/bin/apt-get'), '#!/bin/sh\n', { mode: 0o755 });
  await writeFile(path.join(prefix, 'usr/bin/git'), 'data\n', { mode: 0o644 });
  const env = { ...process.env, MESSAGENT_ROOTFS_PREFIX: prefix, SB_TOOLCHAIN: '/opt/node', SB_BACKEND: 'proot' };
  const client = startClient(t, env);
  const reply = await client.request('tools/call', { name: 'sb_info', arguments: {} });
  const info = JSON.parse(reply.result.content[0].text);
  assert.equal(info.distro, 'debian');
  assert.equal(info.distroVersion, '13');
  assert.equal(info.suite, 'trixie');
  assert.equal(info.packageManager, 'apt');
  assert.equal(info.toolchain, '/opt/node');
  assert.equal(info.backend, 'proot');
  assert.deepEqual(info.tools, ['apt']);
  await client.close();
});

test('sb_pkg apt upgrade refreshes the database and runs a full upgrade', async (t) => {
  const bin = await mkdtemp(path.join(tmpdir(), 'sb-pkg-upgrade-'));
  t.after(() => rm(bin, { recursive: true, force: true }));
  const log = path.join(bin, 'calls');
  await writeFile(path.join(bin, 'apt-get'), `#!/bin/bash\nprintf 'apt-get %s\\n' \"$*\" >> '${log}'\nexit 0\n`, { mode: 0o755 });
  const env = { ...process.env, PATH: `${bin}:${process.env.PATH || ''}` };
  const client = startClient(t, env);
  const reply = await client.request('tools/call', {
    name: 'sb_pkg',
    arguments: { manager: 'apt', action: 'upgrade' },
  });
  assert.equal(reply.result.isError, false);
  assert.equal((await readFile(log, 'utf8')).trim().split('\n').join('|'),
    'apt-get update|apt-get full-upgrade -y');
  await client.close();
});

test('sb_pkg gives apt a noninteractive debconf frontend', async (t) => {
  const bin = await mkdtemp(path.join(tmpdir(), 'sb-pkg-apt-env-'));
  t.after(() => rm(bin, { recursive: true, force: true }));
  const log = path.join(bin, 'calls');
  await writeFile(path.join(bin, 'apt-get'), `#!/bin/bash\nprintf '%s|%s|%s\\n' \"$DEBIAN_FRONTEND\" \"$DEBCONF_NONINTERACTIVE_SEEN\" \"$*\" >> '${log}'\nexit 0\n`, { mode: 0o755 });
  const env = { ...process.env, PATH: `${bin}:${process.env.PATH || ''}` };
  const client = startClient(t, env);
  const reply = await client.request('tools/call', {
    name: 'sb_pkg',
    arguments: { manager: 'apt', action: 'install', names: ['git'] },
  });
  assert.equal(reply.result.isError, false);
  assert.equal((await readFile(log, 'utf8')).trim().split('\n').join('|'),
    'noninteractive|true|update|noninteractive|true|install -y git');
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

test('a timed-out setsid child is killed by its job token', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-setsid-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const pidFile = path.join(dir, 'setsid.pid');
  const client = startClient(t);
  const reply = await client.request('tools/call', {
    name: 'sb_run',
    arguments: { command: `setsid sh -c 'echo $$ > ${pidFile}; exec sleep 30' & wait`, cwd: dir, timeoutMs: 500 },
  });
  assert.equal(reply.result.isError, true);
  assert.match(reply.result.content[0].text, /timed out/);
  const pid = Number(await readFile(pidFile, 'utf8'));
  t.after(() => { try { process.kill(pid, 'SIGKILL'); } catch {} });
  await new Promise((resolve) => setTimeout(resolve, 100));
  assert.throws(() => process.kill(pid, 0), { code: 'ESRCH' });
  await client.close();
});

test('a successful command kills detached descendants at completion', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-success-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const pidFile = path.join(dir, 'detached.pid');
  const client = startClient(t);
  const reply = await client.request('tools/call', {
    name: 'sb_run',
    arguments: {
      command: `setsid sh -c 'echo $$ > ${pidFile}; exec sleep 30' & sleep 0.3; echo done`,
      cwd: dir,
      timeoutMs: 5000,
    },
  });
  assert.equal(reply.result.isError, false);
  assert.match(reply.result.content[0].text, /done/);
  const pid = Number(await readFile(pidFile, 'utf8'));
  t.after(() => { try { process.kill(pid, 'SIGKILL'); } catch {} });
  await new Promise((resolve) => setTimeout(resolve, 100));
  assert.throws(() => process.kill(pid, 0), { code: 'ESRCH' });
  await client.close();
});

test('a previous server job token is killed at the next startup', async (t) => {
  const stale = spawn('sleep', ['30'], {
    detached: true,
    env: { ...process.env, SB_JOB_TOKEN: 'sbjob-stale-before-start' },
  });
  stale.unref();
  t.after(() => { try { process.kill(stale.pid, 'SIGKILL'); } catch {} });
  await new Promise((resolve) => setTimeout(resolve, 100));
  const client = startClient(t);
  await client.request('initialize', { protocolVersion: '2024-11-05', capabilities: {} });
  await new Promise((resolve) => setTimeout(resolve, 100));
  assert.throws(() => process.kill(stale.pid, 0), { code: 'ESRCH' });
  await client.close();
});

test('an MCP cancellation kills the setsid job token', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-cancel-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const pidFile = path.join(dir, 'cancel.pid');
  const client = startClient(t);
  const request = client.request('tools/call', {
    name: 'sb_run',
    arguments: { command: `setsid sh -c 'echo $$ > ${pidFile}; exec sleep 30' & wait`, cwd: dir, timeoutMs: 30000 },
  }, 9001);
  for (let i = 0; i < 100; i += 1) {
    try { await stat(pidFile); break; } catch { await new Promise((resolve) => setTimeout(resolve, 50)); }
  }
  const pid = Number(await readFile(pidFile, 'utf8'));
  t.after(() => { try { process.kill(pid, 'SIGKILL'); } catch {} });
  client.send({ jsonrpc: '2.0', method: 'notifications/cancelled', params: { requestId: 9001 } });
  await request;
  await new Promise((resolve) => setTimeout(resolve, 100));
  assert.throws(() => process.kill(pid, 0), { code: 'ESRCH' });
  await client.close();
});

test('a background sb_run returns a job that wait and output can collect', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-job-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const client = startClient(t);
  const started = await client.request('tools/call', {
    name: 'sb_run',
    arguments: { command: 'printf hi; sleep 0.4; printf bye', cwd: dir, background: true },
  });
  const info = JSON.parse(started.result.content[0].text);
  assert.match(info.jobID, /^sbj-/);
  assert.equal(info.status, 'running');
  const waited = await client.request('tools/call', {
    name: 'sb_job', arguments: { action: 'wait', jobID: info.jobID, waitMs: 5000 },
  });
  assert.equal(JSON.parse(waited.result.content[0].text).status, 'completed');
  const output = await client.request('tools/call', {
    name: 'sb_job', arguments: { action: 'output', jobID: info.jobID },
  });
  assert.match(output.result.content[0].text, /hi.*bye/s);
  const listed = await client.request('tools/call', {
    name: 'sb_job', arguments: { action: 'list' },
  });
  assert.equal(JSON.parse(listed.result.content[0].text).jobs[0].jobID, info.jobID);
  await client.close();
});

test('a background job exposes status/output files and wait marks it consumed', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-job-files-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const homes = path.join(dir, 'homes');
  const client = startClient(t, { ...process.env, SB_HOME_ROOT: homes });
  const session = 'ses_job_files';
  const meta = { 'ai.opencode/sessionID': session };
  const started = await client.request('tools/call', {
    name: 'sb_run',
    arguments: { command: 'printf file-output; sleep 0.3', cwd: dir, background: true },
    _meta: meta,
  });
  const info = JSON.parse(started.result.content[0].text);
  const jobsDir = path.join(homes, session, '.messagent', 'jobs');
  assert.equal((await stat(path.join(homes, session))).mode & 0o777, 0o755);
  const statusFile = path.join(jobsDir, `${info.jobID}.json`);
  const initial = JSON.parse(await readFile(statusFile, 'utf8'));
  assert.equal(initial.status, 'running');
  assert.equal(initial.consumed, false);
  assert.equal(typeof initial.rssBytes, 'number');
  const waited = await client.request('tools/call', {
    name: 'sb_job', arguments: { action: 'wait', jobID: info.jobID, waitMs: 3000 }, _meta: meta,
  });
  assert.equal(JSON.parse(waited.result.content[0].text).status, 'completed');
  const after = JSON.parse(await readFile(statusFile, 'utf8'));
  assert.equal(after.status, 'completed');
  assert.equal(after.consumed, true);
  assert.match(await readFile(path.join(jobsDir, `${info.jobID}.out`), 'utf8'), /file-output/);
  await client.close();
});

test('the app control file kills a job and marks it consumed', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-job-control-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const homes = path.join(dir, 'homes');
  const client = startClient(t, { ...process.env, SB_HOME_ROOT: homes });
  const session = 'ses_job_control';
  const meta = { 'ai.opencode/sessionID': session };
  const started = await client.request('tools/call', {
    name: 'sb_run',
    arguments: { command: 'sleep 30 & wait', cwd: dir, background: true },
    _meta: meta,
  });
  const info = JSON.parse(started.result.content[0].text);
  const controlDir = path.join(homes, session, '.messagent', 'control');
  await writeFile(path.join(controlDir, `cancel-${info.jobID}`), '');
  const waited = await client.request('tools/call', {
    name: 'sb_job', arguments: { action: 'wait', jobID: info.jobID, waitMs: 4000 }, _meta: meta,
  });
  assert.equal(JSON.parse(waited.result.content[0].text).status, 'killed');
  const after = JSON.parse(await readFile(path.join(homes, session, '.messagent', 'jobs', `${info.jobID}.json`), 'utf8'));
  assert.equal(after.consumed, true);
  await client.close();
});

test('sb_job kill terminates a background job', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-job-kill-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const client = startClient(t);
  const started = await client.request('tools/call', {
    name: 'sb_run',
    arguments: { command: 'sleep 30 & wait', cwd: dir, background: true },
  });
  const info = JSON.parse(started.result.content[0].text);
  await client.request('tools/call', { name: 'sb_job', arguments: { action: 'kill', jobID: info.jobID } });
  const waited = await client.request('tools/call', {
    name: 'sb_job', arguments: { action: 'wait', jobID: info.jobID, waitMs: 3000 },
  });
  assert.equal(JSON.parse(waited.result.content[0].text).status, 'killed');
  await client.close();
});

test('a background build lock rejects a second job until the first settles', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-job-lock-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const client = startClient(t);
  const first = await client.request('tools/call', {
    name: 'sb_run', arguments: { command: 'sleep 0.4', cwd: dir, background: true, lockKey: dir },
  });
  const firstInfo = JSON.parse(first.result.content[0].text);
  const second = await client.request('tools/call', {
    name: 'sb_run', arguments: { command: 'sleep 0.1', cwd: dir, background: true, lockKey: dir },
  });
  assert.equal(second.result.isError, true);
  assert.match(second.result.content[0].text, /build lock/);
  await client.request('tools/call', { name: 'sb_job', arguments: { action: 'wait', jobID: firstInfo.jobID, waitMs: 3000 } });
  const third = await client.request('tools/call', {
    name: 'sb_run', arguments: { command: 'sleep 0.1', cwd: dir, background: true, lockKey: dir },
  });
  assert.equal(third.result.isError, false);
  await client.request('tools/call', { name: 'sb_job', arguments: { action: 'kill', jobID: JSON.parse(third.result.content[0].text).jobID } });
  await client.close();
});

test('the job budget reserves one and a half GiB per running job', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-job-budget-RSS-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const client = startClient(t, { ...process.env, SB_JOB_MEM_AVAILABLE_MB: '3072' });
  const started = await client.request('tools/call', {
    name: 'sb_run', arguments: { command: 'sleep 0.2', cwd: dir, background: true },
  });
  const info = JSON.parse(started.result.content[0].text);
  assert.equal(info.limits.maxRunning, 2);
  assert.equal(info.limits.maxRetained, 4);
  assert.equal(info.limits.outputLimit, 3 * 1024 * 1024);
  assert.equal(info.limits.hardLimitMs, 30 * 60 * 1000);
  await client.request('tools/call', { name: 'sb_job', arguments: { action: 'kill', jobID: info.jobID } });
  await client.close();
});

test('the job budget follows available memory', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-job-budget-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const client = startClient(t, { ...process.env, SB_JOB_MEM_AVAILABLE_MB: '512' });
  const first = await client.request('tools/call', {
    name: 'sb_run', arguments: { command: 'sleep 0.4', cwd: dir, background: true },
  });
  const info = JSON.parse(first.result.content[0].text);
  assert.equal(info.limits.maxRunning, 1);
  assert.equal(info.limits.hardLimitMs, 600000);
  assert.equal(info.limits.outputLimit, 512 * 1024);
  const second = await client.request('tools/call', {
    name: 'sb_run', arguments: { command: 'sleep 0.1', cwd: dir, background: true },
  });
  assert.equal(second.result.isError, true);
  assert.match(second.result.content[0].text, /job limit/);
  await client.request('tools/call', { name: 'sb_job', arguments: { action: 'kill', jobID: info.jobID } });
  await client.close();
});

test('a job is visible only to its session', async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), 'sb-job-owner-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const homes = path.join(dir, 'homes');
  const client = startClient(t, { ...process.env, SB_HOME_ROOT: homes });
  const first = await client.request('tools/call', {
    name: 'sb_run',
    arguments: { command: 'sleep 0.3', cwd: dir, background: true },
    _meta: { 'ai.opencode/sessionID': 'ses_job_a' },
  });
  const info = JSON.parse(first.result.content[0].text);
  const hidden = await client.request('tools/call', {
    name: 'sb_job', arguments: { action: 'output', jobID: info.jobID },
    _meta: { 'ai.opencode/sessionID': 'ses_job_b' },
  });
  assert.equal(hidden.result.isError, true);
  assert.match(hidden.result.content[0].text, /not found/);
  const listed = await client.request('tools/call', {
    name: 'sb_job', arguments: { action: 'list' },
    _meta: { 'ai.opencode/sessionID': 'ses_job_b' },
  });
  assert.equal(JSON.parse(listed.result.content[0].text).jobs.length, 0);
  await client.request('tools/call', { name: 'sb_job', arguments: { action: 'kill', jobID: info.jobID }, _meta: { 'ai.opencode/sessionID': 'ses_job_a' } });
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

test('the bundle manifest carries the proot compatibility settings', async () => {
  const manifest = JSON.parse(await readFile(new URL('./sandbox.json', import.meta.url), 'utf8'));
  assert.equal(manifest.schema, 2);
  assert.ok(manifest.command.includes('-0'), 'proot must present a fake root so sb_pkg can use a package manager');
  assert.ok(manifest.command.includes('--kill-on-exit'), 'proot must kill guest daemons when its server exits');
  assert.ok(manifest.command.includes('--link2symlink'), 'proot must emulate hard links on app storage');
  assert.ok(manifest.command.some((arg, index) => arg === '-b'
    && manifest.command[index + 1] === '${SANDBOX_TMP}/shm:/dev/shm'), 'the guest must get a private /dev/shm');
  assert.ok(manifest.command.some((arg, index) => arg === '-b'
    && manifest.command[index + 1] === '${WORKSPACE}:/workspace'), 'the guest must get the host project folder');
  assert.ok(manifest.command.some((arg, index) => arg === '-b'
    && manifest.command[index + 1] === '${HOMES}:/home'), 'the guest must get the app-private homes store');
  assert.ok(!manifest.command.some((arg) => arg.includes('${BUNDLE}')),
    'the host bundle must not be visible in the guest');
  assert.equal(manifest.env.SB_SERVER_CODE, '${SERVER_CODE}');
  assert.equal(manifest.env.SB_WORKSPACE, '${WORKSPACE}');
  assert.equal(manifest.env.SB_HOMES, '${HOMES}');
  assert.equal(manifest.env.SB_PROJECT, '/workspace');
  assert.equal(manifest.env.SB_SANDBOX_MOUNTS, '1');
  assert.equal(manifest.env.SB_SANDBOX_TMP, '${SANDBOX_TMP}');
  assert.equal(manifest.env.PROOT_TMP_DIR, '${SANDBOX_TMP}');
  assert.equal(manifest.env.HOME, '/tmp');
  assert.equal(manifest.env.TMPDIR, '/tmp');
  assert.equal(manifest.env.SB_APP_UID, '${APP_UID}');
  assert.equal(manifest.env.SB_APP_GID, '${APP_GID}');
  const server = await readFile(new URL('./server.mjs', import.meta.url), 'utf8');
  assert.match(server, /default \/workspace/);
  assert.match(server, /process\.env\.SB_PROJECT/);
  assert.doesNotMatch(server, /process\.env\.SB_PROJECT \|\| '\/root'/);
  assert.match(server, /delete process\.env\.SB_SERVER_CODE/);
});

test('the privileged launcher disables mounts when unshare is unavailable', async () => {
  const script = await readFile(new URL('./bin/root-launch.sh', import.meta.url), 'utf8');
  assert.match(script, /if \[ -x \/system\/bin\/unshare \]/);
  assert.match(script, /export SB_SANDBOX_MOUNTS=0/);
});

test('the privileged launcher normalizes files before and after the guest', async () => {
  const script = await readFile(new URL('./bin/root-inner.sh', import.meta.url), 'utf8');
  assert.match(script, /chown" -hR/);
  assert.match(script, /restorecon" -R -D/);
  assert.match(script, /normalize_rootfs/);
  assert.match(script, /normalize_rootfs\nnormalize_workspace\n\nif \[ "\$\{SB_SANDBOX_MOUNTS/);
  assert.match(script, /SB_WORKSPACE/);
  assert.match(script, /export HOME=\/tmp/);
  assert.doesNotMatch(script, /HOME=\/root/);
  assert.match(script, /mount.*--bind.*SB_WORKSPACE/);
  assert.match(script, /mount.*--bind.*SB_HOMES/);
  assert.match(script, /mount.*--bind.*SB_SANDBOX_TMP.*SHM_MOUNT/);
  assert.match(script, /mount.*-t tmpfs tmpfs.*DEV_DIR/);
  assert.match(script, /mknod.*DEV_DIR/);
  assert.match(script, /gpgconf --homedir \/etc\/pacman\.d\/gnupg --kill gpg-agent/);
  assert.doesNotMatch(script, /mount.*--bind.*SB_BUNDLE/, 'the host bundle must not be mounted into the guest');
  assert.match(script, /chroot.*SB_SERVER_CODE/);
});

test('sb_pkg warns and removes rootfs metadata when glibc changes', async (t) => {
  const root = await mkdtemp(path.join(tmpdir(), 'sb-pkg-glibc-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const prefix = path.join(root, 'rootfs');
  const status = path.join(prefix, 'var/lib/dpkg/status');
  const metadata = path.join(prefix, 'etc/messagent/rootfs.json');
  await mkdir(path.dirname(status), { recursive: true });
  await mkdir(path.dirname(metadata), { recursive: true });
  await writeFile(status, 'Package: libc6\nVersion: 2.43\n\n');
  await writeFile(metadata, '{"minKernel":"4.4"}\n');
  const bin = path.join(root, 'bin');
  await mkdir(bin);
  const script = `#!/bin/bash
if [ "$1" = "update" ]; then exit 0; fi
printf 'Package: libc6\\nVersion: 2.44\\n\\n' > '${status}'
printf 'installed\\n'
`;
  await writeFile(path.join(bin, 'apt-get'), script, { mode: 0o755 });
  const env = {
    ...process.env,
    PATH: `${bin}:${process.env.PATH || ''}`,
    MESSAGENT_ROOTFS_PREFIX: prefix,
  };
  const client = startClient(t, env);
  const reply = await client.request('tools/call', {
    name: 'sb_pkg',
    arguments: { manager: 'apt', action: 'install', names: ['libc6'] },
  });
  assert.equal(reply.result.isError, false);
  const text = reply.result.content[0].text;
  assert.match(text, /RootFS warning: glibc version changed to 2\.44/);
  assert.match(text, /Kernel compatibility is not verified\./);
  assert.match(text, /Test the sandbox before relying on it\./);
  await assert.rejects(stat(metadata), (e) => e.code === 'ENOENT');
  await client.close();
});
