// SPDX-License-Identifier: AGPL-3.0-only
//
// The android answer for `@parcel/watcher`, copied into the checkout by `apply-patches.py`.
//
// Why a copy and not a dependency: `@parcel/watcher` publishes prebuilds for darwin/win32/linux-gnu/linux-musl. `watcher.node`
// is a Node-API addon loaded with dlopen, and an app that targets Android 29+ may not load a library out of its own storage
// — the same rule that made proot need `nativeLibraryDir` (proot executes guest binaries through its loader). So android
// gets a watcher written in JavaScript that polls, and the parcel *contract* (`subscribe`/`unsubscribe` plus
// `{type, path}` updates) stays the same, which is all `packages/core/src/filesystem/watcher.ts` uses.
//
// What this costs, said out loud: changes are noticed up to one poll interval late, and a scan is bounded (depth, entries)
// so a huge project root cannot turn into a per-second walk of everything. The only directory watches in this runtime are
// config roots (`packages/core/src/config/watch.ts`), which are small; file watches do not come here at all — those use
// `fs.watch` directly.

import fs from "node:fs"
import path from "node:path"

export type Update = { readonly type: "create" | "update" | "delete"; readonly path: string }
export type Callback = (error: Error | null, updates: readonly Update[]) => void

export interface Options {
  readonly ignore?: readonly string[]
  readonly ignorePaths?: readonly string[]
  readonly ignoreGlobs?: readonly string[]
}

export interface Binding {
  readonly subscribe: (directory: string, callback: Callback, options?: Options) => Promise<void>
  readonly unsubscribe: (directory: string, callback: Callback, options?: Options) => Promise<void>
}

/** Parcel's own watches are pushed by the kernel; a poll trades latency for having no native module at all. */
const INTERVAL_MS = 1500
const MAX_DEPTH = 8
const MAX_ENTRIES = 5000
/** Directories carry no timestamp: their own mtime moves whenever a child is created, which would double every event. */
const DIRECTORY = -1
/** A watch that reports nothing is indistinguishable from one that is not running, so this says which it is. */
const DEBUG = !!process.env.OPENCODE_WATCH_DEBUG

type Watch = {
  readonly timer: ReturnType<typeof setInterval>
  /** False while a scan is still running, so a slow filesystem cannot stack scans on top of each other. */
  busy: boolean
  seen: Map<string, number>
}

/**
 * The same two forms parcel receives: literal paths (already resolved by its wrapper) and compiled glob sources.
 *
 * Measured on the device: the globs are written for paths *inside* the watched root — `SkillScan.ignore` carries a
 * dot-file pattern so that `.hidden` entries are skipped — so matching them against the absolute path throws the whole
 * watch away whenever the root itself lives under a dot directory, which is exactly where config and skills live
 * (`~/.config/opencode/skills`). Absolute paths therefore go through the literal list only; globs see the relative path.
 */
function skipList(root: string, options: Options | undefined) {
  const paths = (options?.ignorePaths ?? []).map((entry) => path.resolve(entry))
  const globs: RegExp[] = []
  for (const source of options?.ignoreGlobs ?? []) {
    try {
      globs.push(new RegExp(source))
    } catch {
      // A glob we cannot compile would silently widen the watch; dropping it keeps the literal paths in force.
    }
  }
  return (file: string) => {
    if (paths.some((entry) => file === entry || file.startsWith(entry + path.sep))) return true
    const relative = path.relative(root, file)
    return globs.some((glob) => glob.test(relative))
  }
}

function scan(root: string, skip: (file: string) => boolean) {
  const seen = new Map<string, number>()
  let budget = MAX_ENTRIES
  const walk = (directory: string, depth: number) => {
    if (depth > MAX_DEPTH || budget <= 0) return
    let entries: fs.Dirent[]
    try {
      entries = fs.readdirSync(directory, { withFileTypes: true })
    } catch {
      // A directory that vanished mid-scan is what the next diff reports, not an error to raise here.
      return
    }
    for (const entry of entries) {
      if (budget-- <= 0) return
      const file = path.join(directory, entry.name)
      if (skip(file)) continue
      if (entry.isDirectory()) {
        seen.set(file, DIRECTORY)
        walk(file, depth + 1)
        continue
      }
      try {
        seen.set(file, fs.statSync(file).mtimeMs)
      } catch {
        // Unreadable entries stay out of the snapshot: a diff that reports them every tick would never be quiet.
      }
    }
  }
  walk(root, 0)
  return seen
}

function diff(previous: Map<string, number>, next: Map<string, number>) {
  const updates: Update[] = []
  for (const [file, mtime] of next) {
    const before = previous.get(file)
    if (before === undefined) updates.push({ type: "create", path: file })
    else if (before !== mtime) updates.push({ type: "update", path: file })
  }
  for (const file of previous.keys()) {
    if (!next.has(file)) updates.push({ type: "delete", path: file })
  }
  return updates
}

export default function pollingBinding(): Binding {
  const watches = new Map<string, Map<Callback, Watch>>()

  return {
    async subscribe(directory, callback, options) {
      const root = path.resolve(directory)
      const skip = skipList(root, options)
      const existing = watches.get(root)
      if (existing?.has(callback)) return
      const watch: Watch = { timer: undefined as unknown as ReturnType<typeof setInterval>, busy: false, seen: new Map() }
      watch.seen = scan(root, skip)
      if (DEBUG) console.log(`watcher-poll: watch ${root} (${watch.seen.size} entries)`)
      watch.timer = setInterval(() => {
        if (watch.busy) return
        watch.busy = true
        try {
          const next = scan(root, skip)
          const updates = diff(watch.seen, next)
          watch.seen = next
          if (DEBUG) console.log(`watcher-poll: ${root} ${next.size} entries, ${updates.length} update(s)`)
          if (updates.length > 0) callback(null, updates)
        } catch (error) {
          // Parcel's callback takes the error the same way; the watch keeps running because one bad tick is not fatal.
          if (DEBUG) console.log(`watcher-poll: ${root} tick failed:`, error)
          callback(error instanceof Error ? error : new Error(String(error)), [])
        } finally {
          watch.busy = false
        }
      }, INTERVAL_MS)
      watch.timer.unref?.()
      const forRoot = existing ?? new Map<Callback, Watch>()
      forRoot.set(callback, watch)
      watches.set(root, forRoot)
    },

    async unsubscribe(directory, callback) {
      const root = path.resolve(directory)
      const forRoot = watches.get(root)
      const watch = forRoot?.get(callback)
      if (!forRoot || !watch) return
      clearInterval(watch.timer)
      forRoot.delete(callback)
      if (forRoot.size === 0) watches.delete(root)
    },
  }
}
