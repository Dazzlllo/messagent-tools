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
import { readFileSync, readdirSync, writeFileSync, appendFileSync, mkdirSync, chmodSync, renameSync, rmSync, existsSync, unlinkSync } from 'node:fs';
import { randomBytes } from 'node:crypto';
import { open, writeFile, mkdir, readdir, stat, readFile, unlink } from 'node:fs/promises';
import process from 'node:process';
import { join } from 'node:path';
import readline from 'node:readline';

const SERVER = { name: 'linux-sandbox', version: '2026.1' };
const PROTOCOL = '2024-11-05';
// The server source is supplied through the environment so the host bundle need not be visible inside the guest.
// Drop it before spawning commands: children do not need a copy and the inherited environment stays bounded.
delete process.env.SB_SERVER_CODE;

/** Output cap: an agent that runs `npm install` gets a flood; the model needs the head and the tail, not 40 MB. */
const MAX_TEXT = 96 * 1024;
const HEAD = 48 * 1024;
const TAIL = 16 * 1024;
const MAX_READ = 64 * 1024;
const activeChildren = new Set();
// Every command carries this environment marker. Setsid/nohup descendants keep inheriting it, so a timeout, a
// cancellation, server shutdown and the next server's startup can find and kill processes that escaped the original
// process group. The marker is deliberately per command, not per session: one job must not kill another job's build.
const JOB_ENV = 'SB_JOB_TOKEN';
const JOB_PREFIX = 'sbjob-';
const jobByRequest = new Map();
const jobs = new Map();
const activeLocks = new Map();
let jobSequence = 0;
const utf8Decoder = new TextDecoder('utf-8', { fatal: true });

const TOOLS = [
  {
    name: 'sb_run',
    description: 'bash -lc; exit/stdout/stderr; cwd default /workspace',
    inputSchema: {
      type: 'object',
      properties: {
        command: { type: 'string' },
        cwd: { type: 'string' },
        timeoutMs: { type: 'integer' },
        background: { type: 'boolean' },
        lockKey: { type: 'string' },
      },
      required: ['command'],
    },
  },
  {
    name: 'sb_job',
    description: 'jobs: list/output/wait/kill',
    inputSchema: {
      type: 'object',
      properties: {
        action: { type: 'string', enum: ['list', 'output', 'wait', 'kill'] },
        jobID: { type: 'string' },
        maxBytes: { type: 'integer' },
        waitMs: { type: 'integer' },
      },
      required: ['action'],
    },
  },
  {
    name: 'sb_read',
    description: 'read text (64KB cap)',
    inputSchema: {
      type: 'object',
      properties: {
        path: { type: 'string' },
        maxBytes: { type: 'integer' },
      },
      required: ['path'],
    },
  },
  {
    name: 'sb_write',
    description: 'write text; parents created',
    inputSchema: {
      type: 'object',
      properties: {
        path: { type: 'string' },
        content: { type: 'string' },
        append: { type: 'boolean' },
      },
      required: ['path', 'content'],
    },
  },
  {
    name: 'sb_ls',
    description: 'list directory',
    inputSchema: {
      type: 'object',
      properties: { path: { type: 'string' } },
      required: [],
    },
  },
  {
    name: 'sb_pkg',
    description: 'packages: list/install/remove/upgrade',
    inputSchema: {
      type: 'object',
      properties: {
        manager: { type: 'string', enum: ['pacman', 'apt'] },
        action: { type: 'string', enum: ['list', 'install', 'remove', 'upgrade'] },
        names: { type: 'array', items: { type: 'string' } },
        timeoutMs: { type: 'integer' },
      },
      required: ['action'],
    },
  },
  {
    name: 'sb_info',
    description: 'sandbox facts',
    inputSchema: { type: 'object', properties: {}, required: [] },
  },
];

/** Bytes one code point takes in UTF-8; a lone surrogate is replaced by U+FFFD, which is three bytes. */
function utf8Bytes(cp) {
  return cp <= 0x7f ? 1 : cp <= 0x7ff ? 2 : cp <= 0xffff ? 3 : 4;
}

/** Longest prefix of text that fits in maxBytes without cutting a code point or a surrogate pair. */
function utf8Prefix(text, maxBytes) {
  let bytes = 0;
  let end = 0;
  while (end < text.length) {
    const cp = text.codePointAt(end);
    const width = cp > 0xffff ? 2 : 1;
    const size = utf8Bytes(cp);
    if (bytes + size > maxBytes) break;
    bytes += size;
    end += width;
  }
  return { text: text.slice(0, end), bytes };
}

/** Longest suffix of text that fits in maxBytes without cutting a code point or a surrogate pair. */
function utf8Suffix(text, maxBytes) {
  let bytes = 0;
  let start = text.length;
  while (start > 0) {
    let from = start - 1;
    const low = text.charCodeAt(from);
    if (low >= 0xdc00 && low <= 0xdfff && from > 0) {
      const high = text.charCodeAt(from - 1);
      if (high >= 0xd800 && high <= 0xdbff) from -= 1;
    }
    const size = utf8Bytes(text.codePointAt(from));
    if (bytes + size > maxBytes) break;
    bytes += size;
    start = from;
  }
  return { text: text.slice(start), bytes };
}

/** Keep the head and the tail of a long text, the same rule the app uses for transcripts (8 KB / 2 KB there). */
function clamp(text, limit = MAX_TEXT) {
  const total = Buffer.byteLength(text, 'utf8');
  if (total <= limit) return text;
  const head = utf8Prefix(text, HEAD);
  const tail = utf8Suffix(text, TAIL);
  const dropped = text.slice(head.text.length, text.length - tail.text.length);
  const lines = dropped.split('\n').length;
  const droppedBytes = total - head.bytes - tail.bytes;
  return `${head.text}\n…${lines} line(s) omitted (${droppedBytes} bytes)…\n${tail.text}`;
}

function textResult(text, isError = false) {
  return { content: [{ type: 'text', text: clamp(text) }], isError };
}

/** True when a buffer is valid UTF-8; binary reads are reported as metadata instead of a replacement-character flood. */
function isUtf8(buffer) {
  try {
    utf8Decoder.decode(buffer);
    return true;
  } catch {
    return false;
  }
}

/** Read the environment of one /proc entry. A permission or disappearance failure is simply not ours. */
function procEnviron(pid) {
  try {
    return readFileSync(`/proc/${pid}/environ`).toString('utf8').split('\0');
  } catch {
    return null;
  }
}

/**
 * Kill every process whose environment carries one job token. This is the escape hatch for setsid/nohup: the
 * command's process group does not include its new session, but the inherited environment still identifies it.
 * Never use a broad pkill/java scan here; only processes explicitly marked by this server are ours.
 */
function killToken(token) {
  if (!token) return;
  let entries;
  try {
    entries = readdirSync('/proc');
  } catch {
    return;
  }
  for (const entry of entries) {
    if (!/^[0-9]+$/.test(entry)) continue;
    const pid = Number(entry);
    if (pid === process.pid) continue;
    const env = procEnviron(entry);
    if (env === null) continue;
    if (!env.includes(`${JOB_ENV}=${token}`)) continue;
    try {
      process.kill(pid, 'SIGKILL');
    } catch {
      // It exited between the read and the signal.
    }
  }
}

/** Current resident memory of one process, or 0 when it exited or /proc is restricted. */
function rssBytesForPid(pid) {
  try {
    const status = readFileSync(`/proc/${pid}/status`, 'utf8');
    const match = /^VmRSS:\s+(\d+)\s+kB/m.exec(status);
    return match ? Number(match[1]) * 1024 : 0;
  } catch {
    return 0;
  }
}

/** Sum RSS for every descendant carrying this job token. Shared pages can be counted more than once; this is an
 * observability number for the page, not an enforced memory limit. */
function tokenRssBytes(token) {
  if (!token) return 0;
  let entries;
  try {
    entries = readdirSync('/proc');
  } catch {
    return 0;
  }
  let total = 0;
  for (const entry of entries) {
    if (!/^[0-9]+$/.test(entry)) continue;
    if (Number(entry) === process.pid) continue;
    const env = procEnviron(entry);
    if (env === null || !env.includes(`${JOB_ENV}=${token}`)) continue;
    total += rssBytesForPid(entry);
  }
  return total;
}

/** Poll resident memory for running jobs and publish it in the same status document the page already reads. */
function pollJobMemory() {
  for (const job of jobs.values()) {
    if (job.status !== 'running' || !job.home) continue;
    const rss = tokenRssBytes(job.token);
    if (rss !== job.rssBytes) {
      job.rssBytes = rss;
      writeJobStatus(job);
    }
  }
}

/** Kill every job token this server (or a dead predecessor) left behind. Used at startup and shutdown. */
function killAllTokens() {
  let entries;
  try {
    entries = readdirSync('/proc');
  } catch {
    return;
  }
  for (const entry of entries) {
    if (!/^[0-9]+$/.test(entry)) continue;
    if (Number(entry) === process.pid) continue;
    const env = procEnviron(entry);
    if (env === null) continue;
    if (!env.some((item) => item.startsWith(`${JOB_ENV}=${JOB_PREFIX}`))) continue;
    try {
      process.kill(Number(entry), 'SIGKILL');
    } catch {
      // It exited between the read and the signal.
    }
  }
}

function killJob(job) {
  if (!job) return;
  killGroup(job.child);
  killToken(job.token);
}

/** Kill a child and everything it started, not only the shell. Commands routinely spawn pipelines and background jobs. */
function killGroup(child) {
  if (!child || child.exitCode !== null || child.signalCode !== null) return;
  try {
    // Each command is its own process-group leader (detached), so a negative pid reaches the whole tree.
    process.kill(-child.pid, 'SIGKILL');
  } catch {
    try {
      child.kill('SIGKILL');
    } catch {
      // It exited between the check and the signal.
    }
  }
}

/** Drop an incomplete trailing UTF-8 sequence, so a byte cap cuts between characters and not inside one. */
function trimIncompleteUtf8(buffer) {
  let end = buffer.length;
  while (end > 0 && (buffer[end - 1] & 0xc0) === 0x80) end -= 1;
  if (end === 0) return buffer;
  const lead = buffer[end - 1];
  const needed = lead >= 0xf0 ? 4 : lead >= 0xe0 ? 3 : lead >= 0xc0 ? 2 : 1;
  return buffer.length - (end - 1) < needed ? buffer.subarray(0, end - 1) : buffer;
}

/** Bounded byte capture for a child stream; decoding happens once at the end, so chunk boundaries cannot split a character. */
function captureBytes(cap) {
  const chunks = [];
  let size = 0;
  return {
    append(chunk) {
      if (size >= cap) return;
      const take = Math.min(chunk.length, cap - size);
      if (take > 0) {
        chunks.push(chunk.subarray(0, take));
        size += take;
      }
    },
    text() {
      return trimIncompleteUtf8(Buffer.concat(chunks)).toString('utf8');
    },
  };
}

/** Clamp a numeric value without letting NaN through. */
function clampNumber(value, min, max) {
  if (!Number.isFinite(value)) return min;
  return Math.max(min, Math.min(max, value));
}

/**
 * Memory-derived job budget. The server runs on a phone shared with Android, so a fixed "four jobs" or "one hour" is
 * wrong on both a small and a large device. Limit background concurrency, retained output, output bytes and the hard
 * wall time from the memory actually available when a job is admitted. The test hook is explicit; production uses
 * /proc/meminfo inside the guest (proot binds it, chroot mounts it when available).
 */
function jobBudget() {
  let availableMiB = 2048;
  try {
    const match = /^MemAvailable:\s+(\d+)\s+kB/m.exec(readFileSync('/proc/meminfo', 'utf8'));
    if (match) availableMiB = Number(match[1]) / 1024;
  } catch {
    // Keep the conservative fallback.
  }
  const override = Number(process.env.SB_JOB_MEM_AVAILABLE_MB);
  if (Number.isFinite(override) && override > 0) availableMiB = override;
  const maxRunning = clampNumber(Math.floor(availableMiB / 1536), 1, 4);
  const maxRetained = clampNumber(maxRunning * 2, 4, 8);
  const outputLimit = clampNumber(Math.floor(availableMiB * 1024), 512 * 1024, 4 * 1024 * 1024);
  const hardLimitMs = clampNumber(Math.floor(availableMiB / 512) * 5 * 60 * 1000, 10 * 60 * 1000, 60 * 60 * 1000);
  return { availableMiB: Math.round(availableMiB), maxRunning, maxRetained, outputLimit, hardLimitMs };
}

function sessionId(meta) {
  const id = meta?.['ai.opencode/sessionID'];
  return typeof id === 'string' && SESSION_ID.test(id) ? id : '';
}

/**
 * The host-visible job directory. The app reads status/output from the per-session homes bind; the daemon watches
 * the same files. The control subdirectory is world-writable inside the app-private home so the app can request a
 * kill without a second RPC channel. Nothing here is exposed to the model except through sb_job.
 */
function jobPaths(home) {
  if (!home) return null;
  const base = join(home, '.messagent');
  return { base, jobs: join(base, 'jobs'), control: join(base, 'control') };
}

function ensureJobPaths(home) {
  const paths = jobPaths(home);
  if (!paths) return null;
  // chroot creates session homes as root with mode 0700, but the App and daemon run as the app uid and must read
  // the job files. The homes store itself is app-private; making the session home traversable adds no cross-app
  // access and lets the page and the synthetic-wake watcher see the same files as the model.
  try {
    chmodSync(home, 0o755);
  } catch {
    // proot already runs as the app uid; a refused chmod is harmless there.
  }
  mkdirSync(paths.jobs, { recursive: true, mode: 0o755 });
  mkdirSync(paths.control, { recursive: true, mode: 0o777 });
  try {
    chmodSync(paths.control, 0o777);
  } catch {
    // proot/chroot may refuse chmod through a bind; the directory still exists.
  }
  return paths;
}

function jobStatusPayload(job) {
  return {
    jobID: job.id,
    sessionID: job.sessionID,
    status: job.status,
    exitCode: job.exitCode,
    startedAt: job.startedAt,
    endedAt: job.endedAt || null,
    consumed: job.consumed === true,
    rssBytes: job.rssBytes || 0,
    lockKey: job.lockKey || '',
    command: job.command,
    limits: job.limits || null,
  };
}

function writeJobStatus(job) {
  if (!job.home) return;
  try {
    const paths = ensureJobPaths(job.home);
    if (!paths) return;
    const file = join(paths.jobs, `${job.id}.json`);
    const tmp = `${file}.tmp-${process.pid}`;
    writeFileSync(tmp, JSON.stringify(jobStatusPayload(job), null, 2), { mode: 0o644 });
    renameSync(tmp, file);
  } catch {
    // A page/daemon status file is observability; failing it must never fail the command or the MCP response.
  }
}

function initJobOutput(job) {
  if (!job.home) return;
  try {
    const paths = ensureJobPaths(job.home);
    if (!paths) return;
    job.outPath = join(paths.jobs, `${job.id}.out`);
    job.errPath = join(paths.jobs, `${job.id}.err`);
    writeFileSync(job.outPath, '', { mode: 0o644 });
    writeFileSync(job.errPath, '', { mode: 0o644 });
  } catch {
    job.outPath = '';
    job.errPath = '';
  }
}

function appendJobOutput(job, stream, chunk) {
  const file = stream === 'err' ? job.errPath : job.outPath;
  const cap = stream === 'err' ? job.errLimit : job.outLimit;
  const used = stream === 'err' ? job.errBytes : job.outBytes;
  if (!file || used >= cap) return;
  const take = Math.min(chunk.length, cap - used);
  if (take <= 0) return;
  try {
    appendFileSync(file, chunk.subarray(0, take));
    if (stream === 'err') job.errBytes += take;
    else job.outBytes += take;
  } catch {
    // Keep the in-memory capture usable even when the page file cannot be written.
  }
}

function removeJobFiles(job) {
  if (!job.home) return;
  try {
    const paths = jobPaths(job.home);
    if (!paths) return;
    for (const name of [`${job.id}.json`, `${job.id}.out`, `${job.id}.err`]) {
      try {
        unlinkSync(join(paths.jobs, name));
      } catch {
        // Already absent.
      }
    }
    try {
      unlinkSync(join(paths.control, `cancel-${job.id}`));
    } catch {
      // No pending request.
    }
  } catch {
    // Best effort.
  }
}

function clearJobState() {
  try {
    for (const session of readdirSync(SESSION_HOME_ROOT)) {
      const paths = jobPaths(join(SESSION_HOME_ROOT, session));
      if (!paths) continue;
      try {
        for (const name of readdirSync(paths.jobs)) rmSync(join(paths.jobs, name), { force: true, recursive: true });
      } catch {
        // No job directory for this home.
      }
      try {
        for (const name of readdirSync(paths.control)) {
          if (name.startsWith('cancel-')) {
            try {
              unlinkSync(join(paths.control, name));
            } catch {
              // Already gone.
            }
          }
        }
      } catch {
        // No control directory.
      }
    }
  } catch {
    // The homes root may not exist in a bare stdio test.
  }
}

function markConsumed(job) {
  if (!job || job.status === 'running' || job.consumed) return;
  job.consumed = true;
  writeJobStatus(job);
}

function pollJobControlFiles() {
  for (const job of jobs.values()) {
    if (!job.home) continue;
    const paths = jobPaths(job.home);
    const request = join(paths.control, `cancel-${job.id}`);
    if (!existsSync(request)) continue;
    try {
      unlinkSync(request);
    } catch {
      // Another reader removed it; the intent is already recorded.
    }
    job.consumed = true;
    if (!job.settled) {
      job.killed = true;
      killJob(job);
    }
    writeJobStatus(job);
  }
}

function runningJobs() {
  let count = 0;
  for (const job of jobs.values()) if (job.status === 'running') count += 1;
  return count;
}

function jobSummary(job) {
  const command = String(job.command || '');
  return {
    jobID: job.id,
    status: job.status,
    exitCode: job.exitCode,
    consumed: job.consumed === true,
    rssBytes: job.rssBytes || 0,
    startedAt: job.startedAt,
    endedAt: job.endedAt || undefined,
    command: command.length > 160 ? `${command.slice(0, 157)}...` : command,
  };
}

function pruneJobs(owner) {
  const budget = jobBudget();
  const done = [...jobs.values()]
    .filter((job) => job.sessionID === owner && job.status !== 'running')
    .sort((a, b) => a.startedAt - b.startedAt);
  while (done.length > budget.maxRetained) {
    const oldest = done.shift();
    jobs.delete(oldest.id);
    removeJobFiles(oldest);
  }
}

function releaseLock(lockKey, holder) {
  if (lockKey && activeLocks.get(lockKey) === holder) activeLocks.delete(lockKey);
}

function finishJob(job, code) {
  if (job.settled) return;
  job.settled = true;
  clearTimeout(job.timer);
  activeChildren.delete(job.child);
  // Clean every descendant that inherited this job's token, including a setsid/nohup child. This is deliberately
  // also done after a normal shell exit: the explicit background API is the only way to keep work after a call.
  killToken(job.token);
  job.endedAt = Date.now();
  job.exitCode = code;
  if (job.killed) job.status = 'killed';
  else if (job.timedOut) job.status = 'timed_out';
  else if (job.error) job.status = 'failed';
  else job.status = code === 0 ? 'completed' : 'failed';
  writeJobStatus(job);
  releaseLock(job.lockKey, job);
  const waiters = job.waiters.splice(0);
  for (const wake of waiters) wake(job);
  pruneJobs(job.sessionID);
}

function waitForJob(job, waitMs) {
  if (job.status !== 'running') return Promise.resolve(job);
  const ms = Number.isFinite(waitMs) && waitMs > 0 ? Math.min(waitMs, 30 * 60 * 1000) : 30000;
  return new Promise((resolve) => {
    let settled = false;
    const finish = () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve(job);
    };
    const timer = setTimeout(() => {
      const index = job.waiters.indexOf(finish);
      if (index >= 0) job.waiters.splice(index, 1);
      finish();
    }, ms);
    job.waiters.push(finish);
  });
}

function getOwnedJob(meta, jobID) {
  if (typeof jobID !== 'string' || jobID === '') return undefined;
  const job = jobs.get(jobID);
  if (!job) return undefined;
  if (job.sessionID !== sessionId(meta)) return undefined;
  return job;
}

function startBackgroundJob(args, home, meta) {
  const budget = jobBudget();
  if (runningJobs() >= budget.maxRunning) {
    return { error: `background job limit reached (${budget.maxRunning} running, memory ${budget.availableMiB} MiB)` };
  }
  const lockKey = typeof args.lockKey === 'string' ? args.lockKey.trim() : '';
  if (lockKey && activeLocks.has(lockKey)) {
    return { error: `build lock ${lockKey} is busy` };
  }
  const token = JOB_PREFIX + randomBytes(12).toString('hex');
  const id = `sbj-${++jobSequence}-${randomBytes(4).toString('hex')}`;
  const job = {
    id,
    sessionID: sessionId(meta),
    home,
    command: args.command,
    token,
    lockKey,
    status: 'running',
    exitCode: null,
    startedAt: Date.now(),
    endedAt: 0,
    killed: false,
    timedOut: false,
    error: '',
    settled: false,
    consumed: false,
    rssBytes: 0,
    waiters: [],
    limits: budget,
    outLimit: budget.outputLimit,
    errLimit: Math.min(budget.outputLimit, 1024 * 1024),
    outBytes: 0,
    errBytes: 0,
    outPath: '',
    errPath: '',
    out: captureBytes(budget.outputLimit),
    err: captureBytes(Math.min(budget.outputLimit, 1024 * 1024)),
  };
  initJobOutput(job);
  const child = spawn('/bin/bash', ['-lc', args.command], {
    cwd: args.cwd || process.env.SB_PROJECT || '/tmp',
    env: { ...sessionEnv(home), PATH: process.env.PATH || '/usr/local/bin:/usr/bin:/bin', [JOB_ENV]: token },
    detached: process.platform !== 'win32',
  });
  job.child = child;
  jobs.set(id, job);
  writeJobStatus(job);
  activeChildren.add(child);
  if (lockKey) activeLocks.set(lockKey, job);
  job.timer = setTimeout(() => {
    job.timedOut = true;
    killJob(job);
  }, budget.hardLimitMs);
  child.stdout.on('data', (b) => {
    job.out.append(b);
    appendJobOutput(job, 'out', b);
  });
  child.stderr.on('data', (b) => {
    job.err.append(b);
    appendJobOutput(job, 'err', b);
  });
  child.once('error', (e) => {
    job.error = e.message;
    finishJob(job, -1);
  });
  child.once('exit', () => {
    // The shell is gone; stop any detached descendants before the stdout/stderr pipes can keep this job alive.
    killToken(token);
  });
  child.once('close', (code) => finishJob(job, code ?? -1));
  return { job };
}

/** Shared, bounded process runner. The caller supplies argv; no shell is involved unless it explicitly asks for bash. */
function runProcess(program, argv, options, timeoutMs, defaultLimit, maxLimit, requestId) {
  return new Promise((resolve) => {
    const limit = Number.isFinite(timeoutMs) && timeoutMs > 0 ? Math.min(timeoutMs, maxLimit) : defaultLimit;
    const token = JOB_PREFIX + randomBytes(12).toString('hex');
    const child = spawn(program, argv, {
      ...options,
      env: { ...(options.env || process.env), [JOB_ENV]: token },
      detached: process.platform !== 'win32',
    });
    activeChildren.add(child);
    const job = { child, token };
    if (requestId !== undefined) jobByRequest.set(requestId, job);
    const out = captureBytes(4 * 1024 * 1024);
    const err = captureBytes(1024 * 1024);
    let timedOut = false;
    let settled = false;
    const finish = (code, extraErr = '') => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      activeChildren.delete(child);
      if (requestId !== undefined && jobByRequest.get(requestId) === job) jobByRequest.delete(requestId);
      resolve({ code, out: out.text(), err: err.text() + extraErr, timedOut });
    };
    const timer = setTimeout(() => {
      timedOut = true;
      killJob(job);
    }, limit);
    child.stdout.on('data', (b) => out.append(b));
    child.stderr.on('data', (b) => err.append(b));
    child.once('error', (e) => finish(-1, e.message));
    child.once('exit', () => {
      // A successful foreground command must not leave a setsid/nohup child behind. This includes build-tool
      // daemons: the explicit background API is the only way to keep work after a call returns.
      killToken(token);
    });
    child.once('close', (code) => finish(code ?? -1));
  });
}

const SESSION_HOME_ROOT = process.env.SB_HOME_ROOT || '/home';
const SESSION_ID = /^[A-Za-z0-9_-]{1,128}$/;

/** The private HOME of the conversation that made this call, or '' when the runtime supplied no usable id. */
function sessionHome(meta) {
  const id = meta?.['ai.opencode/sessionID'];
  if (typeof id !== 'string' || !SESSION_ID.test(id)) return '';
  return `${SESSION_HOME_ROOT}/${id}`;
}

function sessionEnv(home) {
  if (!home) return process.env;
  return {
    ...process.env,
    HOME: home,
    XDG_CONFIG_HOME: `${home}/.config`,
    XDG_CACHE_HOME: `${home}/.cache`,
    XDG_DATA_HOME: `${home}/.local/share`,
    XDG_STATE_HOME: `${home}/.local/state`,
  };
}

async function ensureSessionHome(home) {
  if (!home) return;
  await mkdir(`${home}/.config`, { recursive: true, mode: 0o700 });
  await mkdir(`${home}/.cache`, { recursive: true, mode: 0o700 });
  await mkdir(`${home}/.local/share`, { recursive: true, mode: 0o700 });
  await mkdir(`${home}/.local/state`, { recursive: true, mode: 0o700 });
}

function runCommand({ command, cwd, timeoutMs }, home, requestId) {
  return runProcess('/bin/bash', ['-lc', command], {
    cwd: cwd || process.env.SB_PROJECT || '/tmp',
    env: { ...sessionEnv(home), PATH: process.env.PATH || '/usr/local/bin:/usr/bin:/bin' },
  }, timeoutMs, 120000, 30 * 60 * 1000, requestId);
}

/** Run an argv without a shell: package names are data, never syntax. */
function runProgram(program, argv, timeoutMs, home, extraEnv = {}) {
  return runProcess(program, argv, { cwd: '/', env: { ...sessionEnv(home), ...extraEnv } }, timeoutMs, 10 * 60 * 1000, 15 * 60 * 1000);
}

/** Debian maintainer scripts run without a terminal; make debconf choose the noninteractive frontend. */
const APT_ENV = { DEBIAN_FRONTEND: 'noninteractive', DEBCONF_NONINTERACTIVE_SEEN: 'true' };

/** Location of pacman's GnuPG home. The environment override exists so the stdio tests can watch the preflight without
 * touching a host's own /etc. */
const PACMAN_KEYRING = process.env.MESSAGENT_PACMAN_KEYRING || '/etc/pacman.d/gnupg';
const PACMAN_KEYRING_MARKER = `${PACMAN_KEYRING}/.messagent-populated`;

/**
 * The stock Arch Linux ARM rootfs carries the keyring packages but not an initialized GnuPG home, so the first `pacman
 * -S` fails with "Public keyring not found". A package install waits for that one-time setup; the marker keeps later
 * calls from repeating it. The marker is written only after both commands succeed, so an interrupted run retries.
 * Returns null when the keyring is usable, or a sentence plus the command output when setup failed.
 */
async function ensurePacmanKeyring(timeoutMs, home) {
  try {
    await stat(PACMAN_KEYRING_MARKER);
    return null;
  } catch {
    // Not initialized yet, or the marker is gone: run the idempotent setup.
  }
  for (const args of [['--init'], ['--populate', 'archlinuxarm']]) {
    const r = await runProgram('pacman-key', args, timeoutMs, home);
    if (r.code !== 0 || r.timedOut) {
      const body = [r.out, r.err].filter(Boolean).join('\n') || '(no output)';
      return `pacman-key ${args.join(' ')} failed (exit ${r.code}${r.timedOut ? ', timed out' : ''})\n${body}`;
    }
  }
  try {
    await mkdir(PACMAN_KEYRING, { recursive: true });
    await writeFile(PACMAN_KEYRING_MARKER, 'initialized by the Messagent sandbox\n', 'utf8');
  } catch {
    // A read-only keyring directory can still be usable; the next install retries the idempotent setup instead.
  }
  return null;
}


/// The guest paths can be prefixed in the stdio tests; on a device the prefix is empty and `/` is the rootfs.
const ROOTFS_PREFIX = process.env.MESSAGENT_ROOTFS_PREFIX || '';
const ROOTFS_METADATA = `${ROOTFS_PREFIX}/etc/messagent/rootfs.json`;

/** The image's own build metadata, or an empty object when the tree predates it. */
async function readRootfsMetadata() {
  try {
    const parsed = JSON.parse(await readFile(ROOTFS_METADATA, 'utf8'));
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : {};
  } catch {
    // Missing or unreadable metadata is expected for old images and after a glibc-changing transaction; the tools
    // below still identify the package manager from the tree itself.
    return {};
  }
}

const ROOTFS_TOOL_PATHS = {
  sh: ['bin/sh', 'usr/bin/sh', 'bin/busybox'],
  node: ['usr/bin/node', 'bin/node', 'usr/local/bin/node'],
  npm: ['usr/bin/npm', 'bin/npm', 'usr/local/bin/npm'],
  pnpm: ['usr/bin/pnpm', 'bin/pnpm', 'usr/local/bin/pnpm', 'usr/local/bin/corepack'],
  git: ['usr/bin/git', 'bin/git'],
  python3: ['usr/bin/python3', 'bin/python3'],
  apk: ['sbin/apk', 'usr/sbin/apk'],
  pacman: ['usr/bin/pacman'],
  apt: ['usr/bin/apt-get', 'usr/bin/apt'],
  dpkg: ['usr/bin/dpkg'],
};

/** Tools the root filesystem really has. A path that exists without an execute bit is data, not a tool. */
async function probeRootfsTools() {
  const found = {};
  for (const [name, paths] of Object.entries(ROOTFS_TOOL_PATHS)) {
    for (const rel of paths) {
      try {
        const st = await stat(`${ROOTFS_PREFIX}/${rel}`);
        if (st.isFile() && (st.mode & 0o111) !== 0) {
          found[name] = rel;
          break;
        }
      } catch {
        // This candidate is absent; try the next.
      }
    }
  }
  return found;
}

/** The package manager the image was built for, falling back to what the tree actually carries. */
async function resolvePackageManager(requested, metadata, tools) {
  if (requested === 'apt' || requested === 'pacman') return requested;
  if (metadata.packageManager === 'apt' || metadata.packageManager === 'pacman') {
    return metadata.packageManager;
  }
  return tools.apt && !tools.pacman ? 'apt' : 'pacman';
}

/** Reads the installed libc package without spawning it. A glibc upgrade can make new processes fail before a
 * comparison would be useful, so the package database is the honest source. */
async function readLibcVersion() {
  try {
    const local = `${ROOTFS_PREFIX}/var/lib/pacman/local`;
    for (const name of await readdir(local)) {
      if (!name.startsWith('glibc-')) continue;
      const desc = await readFile(`${local}/${name}/desc`, 'utf8');
      const lines = desc.split('\n');
      const at = lines.indexOf('%VERSION%');
      const version = at >= 0 ? lines[at + 1]?.trim() : '';
      if (version) return version;
    }
  } catch {
    // Not an Arch rootfs.
  }
  try {
    const status = await readFile(`${ROOTFS_PREFIX}/var/lib/dpkg/status`, 'utf8');
    for (const block of status.split(/\n\n+/)) {
      if (!/^Package: libc6$/m.test(block)) continue;
      const version = /^Version: (.+)$/m.exec(block)?.[1]?.trim();
      if (version) return version;
    }
  } catch {
    // Not a Debian rootfs.
  }
  return '';
}

/** Drops the build metadata once glibc changes: its minKernel no longer describes the installed libc. */
async function removeRootfsMetadata() {
  try {
    await unlink(ROOTFS_METADATA);
    return true;
  } catch (e) {
    return e?.code === 'ENOENT';
  }
}

async function callTool(name, args, meta, requestId) {
  const home = sessionHome(meta);
  await ensureSessionHome(home);
  switch (name) {
    case 'sb_run': {
      if (typeof args?.command !== 'string' || args.command === '') return textResult('command must be a non-empty string', true);
      if (args.cwd !== undefined && typeof args.cwd !== 'string') return textResult('cwd must be a string', true);
      if (args.background !== undefined && typeof args.background !== 'boolean') return textResult('background must be a boolean', true);
      if (args.lockKey !== undefined && (typeof args.lockKey !== 'string' || args.lockKey.length > 256)) {
        return textResult('lockKey must be a string of at most 256 characters', true);
      }
      const lockKey = typeof args.lockKey === 'string' ? args.lockKey.trim() : '';
      if (args.background === true) {
        const started = startBackgroundJob({ ...args, lockKey }, home, meta);
        if (started.error) return textResult(started.error, true);
        return textResult(JSON.stringify({ jobID: started.job.id, status: started.job.status, limits: jobBudget() }, null, 2));
      }
      let holder;
      if (lockKey) {
        if (activeLocks.has(lockKey)) return textResult(`build lock ${lockKey} is busy`, true);
        holder = { id: 'foreground' };
        activeLocks.set(lockKey, holder);
      }
      try {
        const r = await runCommand(args, home, requestId);
        const parts = [];
        if (r.out) parts.push(r.out);
        if (r.err) parts.push(`[stderr]\n${r.err}`);
        if (r.timedOut) parts.push('[timed out — the command was killed]');
        const body = parts.join('\n') || '(no output)';
        const summary = `exit ${r.code}\n${body}`;
        return { content: [{ type: 'text', text: clamp(summary) }], isError: r.code !== 0 || r.timedOut };
      } finally {
        releaseLock(lockKey, holder);
      }
    }
    case 'sb_job': {
      const action = args?.action;
      if (!['list', 'output', 'wait', 'kill'].includes(action)) return textResult('action must be list, output, wait or kill', true);
      if (action === 'list') {
        const owner = sessionId(meta);
        const own = [...jobs.values()].filter((job) => job.sessionID === owner).sort((a, b) => a.startedAt - b.startedAt);
        return textResult(JSON.stringify({ limits: jobBudget(), running: runningJobs(), jobs: own.map(jobSummary) }, null, 2));
      }
      const job = getOwnedJob(meta, args?.jobID);
      if (!job) return textResult('job not found for this session', true);
      if (action === 'output') {
        const requested = Number.isFinite(args.maxBytes) && args.maxBytes > 0 ? Math.floor(args.maxBytes) : 65536;
        const max = Math.min(requested, jobBudget().outputLimit, 4 * 1024 * 1024);
        const parts = [];
        if (job.out.text()) parts.push(job.out.text());
        if (job.err.text()) parts.push(`[stderr]\n${job.err.text()}`);
        if (job.error) parts.push(`[error] ${job.error}`);
        const body = parts.join('\n') || '(no output)';
        markConsumed(job);
        return textResult(`jobID: ${job.id}\nstatus: ${job.status}\nexit: ${job.exitCode ?? 'running'}\n${clamp(body, max)}`);
      }
      if (action === 'wait') {
        const waited = await waitForJob(job, args?.waitMs);
        markConsumed(waited);
        return textResult(JSON.stringify(jobSummary(waited), null, 2));
      }
      if (action === 'kill') {
        job.killed = true;
        job.consumed = true;
        writeJobStatus(job);
        killJob(job);
        return textResult(`kill requested for ${job.id}; use sb_job wait to observe settlement`);
      }
      return textResult('unknown job action', true);
    }
    case 'sb_read': {
      if (typeof args?.path !== 'string' || args.path === '') return textResult('path must be a non-empty string', true);
      const requested = Number.isFinite(args.maxBytes) && args.maxBytes > 0 ? Math.floor(args.maxBytes) : MAX_READ;
      const max = Math.min(requested, MAX_READ);
      const file = await open(args.path, 'r');
      let total = 0;
      try {
        // Read at most max + 1 bytes. Reading the whole file first (then slicing) let one tool call load a multi-GB file
        // into memory, and trusting maxBytes let the caller raise the documented 64 KB cap without bound.
        const buf = Buffer.alloc(max + 1);
        while (total < buf.length) {
          const { bytesRead } = await file.read(buf, total, buf.length - total, null);
          if (bytesRead === 0) break;
          total += bytesRead;
        }
        const truncated = total > max;
        const raw = buf.subarray(0, Math.min(total, max));
        const textBytes = truncated ? trimIncompleteUtf8(raw) : raw;
        if (raw.includes(0) || !isUtf8(textBytes)) {
          return textResult(`binary file: ${args.path} (${total} bytes read; use sb_run with xxd or base64)`);
        }
        const shown = textBytes.toString('utf8');
        return textResult(shown + (truncated ? `\n…truncated at ${max} bytes…` : ''));
      } finally {
        await file.close();
      }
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
      const metadata = await readRootfsMetadata();
      const tools = await probeRootfsTools();
      const manager = await resolvePackageManager(args?.manager, metadata, tools);
      const action = ['list', 'install', 'remove', 'upgrade'].includes(args?.action) ? args.action : '';
      if (!action) return textResult('action must be list | install | remove | upgrade', true);
      const names = Array.isArray(args?.names) ? args.names.map(String).filter(Boolean) : [];
      if ((action === 'install' || action === 'remove') && names.length === 0) {
        return textResult('install/remove need names', true);
      }
      if (action === 'upgrade' && names.length > 0) return textResult('upgrade takes no names', true);
      // A leading dash would be parsed by pacman/apt-get as an option, not as a package. The claim that package names
      // are data only holds if option-shaped names are refused before the manager sees them.
      if (names.some((n) => !/^[A-Za-z0-9@+._][A-Za-z0-9@+._-]*$/.test(n))) {
        return textResult('invalid package name', true);
      }
      const argv = manager === 'pacman'
        ? action === 'list' ? ['-Q']
          // Arch does not support partial upgrades. A pacman install is a full transaction so the
          // package that needs a newer glibc and the whole base that supplies it move together.
          : action === 'install' ? ['-Syu', '--needed', '--noconfirm', ...names]
            : action === 'upgrade' ? ['-Syu', '--noconfirm']
              : ['-Rns', '--noconfirm', ...names]
        : action === 'list' ? ['-l']
          : action === 'install' ? ['install', '-y', ...names]
            : action === 'upgrade' ? ['full-upgrade', '-y']
              : ['remove', '-y', ...names];
      const program = manager === 'pacman' ? 'pacman' : action === 'list' ? 'dpkg' : 'apt-get';
      const upgrades = action === 'install' || action === 'upgrade';
      const libcBefore = upgrades ? await readLibcVersion() : '';
      if (manager === 'pacman' && upgrades) {
        const keyringProblem = await ensurePacmanKeyring(args?.timeoutMs, home);
        if (keyringProblem) return textResult(keyringProblem, true);
      }
      if (upgrades && manager === 'apt') {
        // Debian stable does not have Arch's rolling partial-upgrade rule; sync apt before resolving the transaction.
        const refresh = await runProgram('apt-get', ['update'], args?.timeoutMs, home, APT_ENV);
        if (refresh.code !== 0 || refresh.timedOut) {
          const parts = [`refresh exit ${refresh.code}`];
          if (refresh.out) parts.push(refresh.out);
          if (refresh.err) parts.push(`[stderr]\n${refresh.err}`);
          if (refresh.timedOut) parts.push('[timed out — the command was killed]');
          return { content: [{ type: 'text', text: clamp(parts.join('\n')) }], isError: true };
        }
      }
      const r = await runProgram(program, argv, args?.timeoutMs, home, manager === 'apt' ? APT_ENV : {});
      const parts = [`exit ${r.code}`];
      if (r.out) parts.push(r.out);
      if (r.err) parts.push(`[stderr]\n${r.err}`);
      if (r.timedOut) parts.push('[timed out — the command was killed]');
      if (upgrades) {
        const libcAfter = await readLibcVersion();
        if (libcBefore && libcAfter && libcBefore !== libcAfter) {
          const removed = await removeRootfsMetadata();
          parts.push(`RootFS warning: glibc version changed to ${libcAfter}`);
          parts.push('Kernel compatibility is not verified.');
          parts.push('Test the sandbox before relying on it.');
          if (!removed) parts.push('RootFS metadata could not be removed.');
        }
      }
      return { content: [{ type: 'text', text: clamp(parts.join('\n')) }], isError: r.code !== 0 || r.timedOut };
    }
    case 'sb_info': {
      const metadata = await readRootfsMetadata();
      const info = {
        rootfs: process.env.SB_ROOTFS || '(unknown)',
        bundle: process.env.SB_BUNDLE || '(unknown)',
        backend: process.env.SB_BACKEND || '',
        distro: metadata.distro || '',
        distroVersion: metadata.distroVersion || '',
        suite: metadata.suite || '',
        packageManager: metadata.packageManager || '',
        node: process.version,
        uid: typeof process.getuid === 'function' ? process.getuid() : null,
        cwd: process.cwd(),
        path: process.env.PATH,
        home: home || process.env.HOME,
        toolchain: process.env.SB_TOOLCHAIN || '',
        tools: Object.keys(await probeRootfsTools()).sort(),
      };
      return textResult(JSON.stringify(info, null, 2));
    }
    default:
      return textResult(`unknown tool: ${name}`, true);
  }
}

function reply(id, result, error) {
  // A notification has no id and must never receive a response, whatever method it names.
  if (id === undefined) return;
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
        return reply(id, await callTool(name, params?.arguments || {}, params?._meta, msg.id));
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

function stopChildren() {
  for (const child of activeChildren) killGroup(child);
  killAllTokens();
}

for (const [signal, code] of [['SIGINT', 130], ['SIGTERM', 143], ['SIGHUP', 129]]) {
  process.once(signal, () => {
    stopChildren();
    process.exit(code);
  });
}

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
// The MCP server is the only guest-side owner of these commands. A previous server may have been SIGKILLed before
// its own cleanup, so remove every old job marker before serving new work. The page/daemon state files are scoped to
// this server instance: no cross-restart job history is promised, and a stale running row would be a lie.
killAllTokens();
clearJobState();
const controlTimer = setInterval(() => {
  pollJobControlFiles();
  pollJobMemory();
}, 1000);
controlTimer.unref?.();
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
  if (msg.method === 'notifications/cancelled') {
    const job = jobByRequest.get(msg.params?.requestId);
    if (job) killJob(job);
    continue;
  }
  // Long commands stay in flight while ping, reads and other calls are served. JSON-RPC replies are matched by id, so
  // completion order is free; awaiting each message serialized every tool behind one slow command.
  void handle(msg).catch((e) => {
    reply(msg?.id, null, { code: -32603, message: e && e.message ? e.message : String(e) });
  });
}
// stdin EOF means the client is gone. Do not leave detached command groups running after the server itself exits.
stopChildren();
