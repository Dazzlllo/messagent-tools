// SPDX-License-Identifier: AGPL-3.0-only
//
// The sandbox's MCP server: it runs *inside* the Linux userland (chroot through su, or proot without root) and answers
// JSON-RPC over stdio. Everything it offers is a tool the agent can call; nothing else is exposed.
//
// Why the obvious design: the runtime talks MCP to a **separate process** , and that process is the only thing
// that knows it is inside a userland. Running commands here — rather than asking the host to run them — means the agent
// gets the distribution's tools (`bash`, `git`, `npm`, `python3`) with the distribution's `PATH`, exactly as if it had
// a terminal in that rootfs.
//
// No dependencies on purpose: this file is copied into a bundle and executed by the rootfs's own `node`, so it must load
// with nothing but the standard library. `npm install` inside the userland would otherwise be a prerequisite for the
// sandbox that exists to run `npm install`.
import { spawn } from 'node:child_process';
import { readFile, writeFile, mkdir, readdir, stat } from 'node:fs/promises';
import process from 'node:process';
import readline from 'node:readline';

const SERVER = { name: 'linux-sandbox', version: '2026.1' };
const PROTOCOL = '2024-11-05';

/** Output cap: an agent that runs `npm install` gets a flood; the model needs the head and the tail, not 40 MB. */
const MAX_TEXT = 96 * 1024;
const HEAD = 48 * 1024;
const TAIL = 16 * 1024;

const TOOLS = [
  {
    name: 'sb_run',
    // Descriptions here are prompt text, paid on every turn: one index line each, detail lives in skill `sandbox`
    // (`tools/tool-budget.mjs` holds the budget).
    description: 'bash -lc in the Linux userland -> exit code, stdout, stderr',
    inputSchema: {
      type: 'object',
      properties: {
        command: { type: 'string', description: 'passed to bash -lc' },
        cwd: { type: 'string', description: 'default /root' },
        timeoutMs: { type: 'integer', description: 'default 120000' },
      },
      required: ['command'],
    },
  },
  {
    name: 'sb_read',
    description: 'read a text file (cap 64 KB, head/tail elision)',
    inputSchema: {
      type: 'object',
      properties: {
        path: { type: 'string', description: 'absolute path inside' },
        maxBytes: { type: 'integer', description: 'default 65536' },
      },
      required: ['path'],
    },
  },
  {
    name: 'sb_write',
    description: 'write a text file, parents created',
    inputSchema: {
      type: 'object',
      properties: {
        path: { type: 'string', description: 'absolute path inside' },
        content: { type: 'string', description: 'overwrites' },
        append: { type: 'boolean', description: 'default false' },
      },
      required: ['path', 'content'],
    },
  },
  {
    name: 'sb_ls',
    description: 'list a directory: name, type, size',
    inputSchema: {
      type: 'object',
      properties: { path: { type: 'string', description: 'default /' } },
      required: [],
    },
  },
  {
    name: 'sb_pkg',
    description: 'distro packages: list | install | remove (pacman or apt)',
    inputSchema: {
      type: 'object',
      properties: {
        manager: { type: 'string', enum: ['pacman', 'apt'], description: 'default pacman' },
        action: { type: 'string', enum: ['list', 'install', 'remove'], description: 'default list' },
        names: { type: 'array', items: { type: 'string' }, description: 'for install/remove' },
        timeoutMs: { type: 'integer', description: 'default 600000' },
      },
      required: ['action'],
    },
  },
  {
    name: 'sb_info',
    description: 'sandbox facts: rootfs, uid, backend, toolchain it has',
    inputSchema: { type: 'object', properties: {}, required: [] },
  },
];

/** Keep the head and the tail of a long text, the same rule the app uses for transcripts (8 KB / 2 KB there). */
function clamp(text, limit = MAX_TEXT) {
  if (text.length <= limit) return text;
  const head = text.slice(0, HEAD);
  const tail = text.slice(-TAIL);
  const dropped = text.slice(HEAD, text.length - TAIL);
  const lines = dropped.split('\n').length;
  return `${head}\n…已省略 ${lines} 行（${dropped.length} 字符）…\n${tail}`;
}

function textResult(text, isError = false) {
  return { content: [{ type: 'text', text: clamp(text) }], isError };
}

function runCommand({ command, cwd, timeoutMs }) {
  return new Promise((resolve) => {
    const limit = Number.isFinite(timeoutMs) && timeoutMs > 0 ? Math.min(timeoutMs, 30 * 60 * 1000) : 120000;
    const child = spawn('/bin/bash', ['-lc', command], {
      cwd: cwd || '/root',
      env: { ...process.env, PATH: process.env.PATH || '/usr/local/bin:/usr/bin:/bin' },
    });
    let out = '';
    let err = '';
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      child.kill('SIGKILL');
    }, limit);
    child.stdout.on('data', (b) => {
      if (out.length < 4 * 1024 * 1024) out += b.toString('utf8');
    });
    child.stderr.on('data', (b) => {
      if (err.length < 1024 * 1024) err += b.toString('utf8');
    });
    child.on('error', (e) => {
      clearTimeout(timer);
      resolve({ code: -1, out, err: `${err}${e.message}`, timedOut });
    });
    child.on('close', (code) => {
      clearTimeout(timer);
      resolve({ code: code ?? -1, out, err, timedOut });
    });
  });
}

/** Run an argv without a shell: package names are data, never syntax. */
function runProgram(program, argv, timeoutMs) {
  return new Promise((resolve) => {
    const limit = Number.isFinite(timeoutMs) && timeoutMs > 0 ? Math.min(timeoutMs, 15 * 60 * 1000) : 10 * 60 * 1000;
    const child = spawn(program, argv, { cwd: '/', env: process.env });
    let out = '';
    let err = '';
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      child.kill('SIGKILL');
    }, limit);
    child.stdout.on('data', (b) => {
      if (out.length < 4 * 1024 * 1024) out += b.toString('utf8');
    });
    child.stderr.on('data', (b) => {
      if (err.length < 1024 * 1024) err += b.toString('utf8');
    });
    child.on('error', (e) => {
      clearTimeout(timer);
      resolve({ code: -1, out, err: `${err}${e.message}`, timedOut });
    });
    child.on('close', (code) => {
      clearTimeout(timer);
      resolve({ code: code ?? -1, out, err, timedOut });
    });
  });
}

async function callTool(name, args) {
  switch (name) {
    case 'sb_run': {
      const r = await runCommand(args || {});
      const parts = [];
      if (r.out) parts.push(r.out);
      if (r.err) parts.push(`[stderr]\n${r.err}`);
      if (r.timedOut) parts.push('[timed out — the command was killed]');
      const body = parts.join('\n') || '(no output)';
      const summary = `exit ${r.code}\n${body}`;
      return { content: [{ type: 'text', text: clamp(summary) }], isError: r.code !== 0 || r.timedOut };
    }
    case 'sb_read': {
      const max = Number.isFinite(args?.maxBytes) && args.maxBytes > 0 ? args.maxBytes : 64 * 1024;
      const buf = await readFile(args.path);
      const slice = buf.subarray(0, max);
      return textResult(slice.toString('utf8') + (buf.length > max ? `\n…truncated at ${max} of ${buf.length} bytes…` : ''));
    }
    case 'sb_write': {
      const path = args.path;
      const dir = path.replace(/\/[^/]+$/, '');
      if (dir && dir !== path) await mkdir(dir, { recursive: true });
      await writeFile(path, args.content ?? '', { encoding: 'utf8', flag: args.append ? 'a' : 'w' });
      return textResult(`wrote ${Buffer.byteLength(args.content ?? '', 'utf8')} bytes to ${path}`);
    }
    case 'sb_ls': {
      const dir = args?.path || '/';
      const entries = await readdir(dir, { withFileTypes: true });
      const rows = [];
      for (const e of entries.slice(0, 500)) {
        let size = 0;
        try {
          size = (await stat(`${dir.replace(/\/$/, '')}/${e.name}`)).size;
        } catch {
          // a dangling symlink or a racing delete: the name is still worth listing
        }
        rows.push(`${e.isDirectory() ? 'd' : e.isSymbolicLink() ? 'l' : '-'} ${String(size).padStart(9)} ${e.name}`);
      }
      const more = entries.length > 500 ? `\n…${entries.length - 500} more entries…` : '';
      return textResult(`# ${dir}\n${rows.join('\n')}${more}`);
    }
    case 'sb_pkg': {
      const manager = args?.manager === 'apt' ? 'apt' : 'pacman';
      const action = ['list', 'install', 'remove'].includes(args?.action) ? args.action : '';
      if (!action) return textResult('action must be list | install | remove', true);
      const names = Array.isArray(args?.names) ? args.names.map(String).filter(Boolean) : [];
      if ((action === 'install' || action === 'remove') && names.length === 0) {
        return textResult('install/remove need names', true);
      }
      if (names.some((n) => !/^[A-Za-z0-9@+._-]+$/.test(n))) {
        return textResult('invalid package name', true);
      }
      const argv = manager === 'pacman'
        ? action === 'list' ? ['-Q']
          : action === 'install' ? ['-S', '--needed', '--noconfirm', ...names]
            : ['-Rns', '--noconfirm', ...names]
        : action === 'list' ? ['-l']
          : action === 'install' ? ['install', '-y', ...names]
            : ['remove', '-y', ...names];
      const program = manager === 'pacman' ? 'pacman' : action === 'list' ? 'dpkg' : 'apt-get';
      const r = await runProgram(program, argv, args?.timeoutMs);
      const parts = [`exit ${r.code}`];
      if (r.out) parts.push(r.out);
      if (r.err) parts.push(`[stderr]\n${r.err}`);
      if (r.timedOut) parts.push('[timed out — the command was killed]');
      return { content: [{ type: 'text', text: clamp(parts.join('\n')) }], isError: r.code !== 0 || r.timedOut };
    }
    case 'sb_info': {
      const info = {
        rootfs: process.env.SB_ROOTFS || '(unknown)',
        bundle: process.env.SB_BUNDLE || '(unknown)',
        node: process.version,
        uid: typeof process.getuid === 'function' ? process.getuid() : process.getuid,
        cwd: process.cwd(),
        path: process.env.PATH,
        home: process.env.HOME,
      };
      return textResult(JSON.stringify(info, null, 2));
    }
    default:
      return textResult(`unknown tool: ${name}`, true);
  }
}

function reply(id, result, error) {
  const msg = error ? { jsonrpc: '2.0', id, error } : { jsonrpc: '2.0', id, result };
  process.stdout.write(`${JSON.stringify(msg)}\n`);
}

async function handle(msg) {
  const { id, method, params } = msg;
  // A notification (no id) gets no answer, ever: sending one corrupts the client's state machine.
  switch (method) {
    case 'initialize':
      return reply(id, {
        protocolVersion: PROTOCOL,
        capabilities: { tools: {} },
        serverInfo: SERVER,
      });
    case 'notifications/initialized':
    case 'initialized':
      return undefined;
    case 'ping':
      return reply(id, {});
    case 'tools/list':
      return reply(id, { tools: TOOLS });
    case 'tools/call': {
      const name = params?.name;
      try {
        return reply(id, await callTool(name, params?.arguments || {}));
      } catch (e) {
        // A tool that throws is a tool result, not a protocol error: the model should see the message and retry.
        return reply(id, textResult(`${e && e.message ? e.message : String(e)}`, true));
      }
    }
    default:
      if (id === undefined) return undefined;
      return reply(id, null, { code: -32601, message: `method not found: ${method}` });
  }
}

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
for await (const line of rl) {
  const trimmed = line.trim();
  if (!trimmed) continue;
  let msg;
  try {
    msg = JSON.parse(trimmed);
  } catch {
    reply(null, null, { code: -32700, message: 'parse error' });
    continue;
  }
  await handle(msg);
}
