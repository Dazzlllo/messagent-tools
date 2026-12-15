#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Make an upstream opencode checkout able to compile for Android/bionic.

Run against a fresh clone of the pinned tag. Every edit is idempotent (a marker line records that it was applied), and every
edit is a *build recipe* change, not a behaviour change for other platforms.

Why patches at all: upstream supports linux/darwin/win32. Android is a linux target with a different libc, so the target
table, two native-dependency resolutions and one define need an android answer. The list is short because Bun itself ships
an `aarch64-android` runtime since 1.4.0 — the heavy cross-compilation other projects document is not needed.
"""
import pathlib
import sys

MARK = "runtime-android: patched"
HERE = pathlib.Path(__file__).resolve().parent


def place(source: pathlib.Path, target: pathlib.Path, *, note: str) -> bool:
    """Copy a file we own into the checkout. Same file, same bytes, every run."""
    text = source.read_text()
    if target.exists() and target.read_text() == text:
        print(f"  = {target.name}: already in place ({note})")
        return False
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(text)
    print(f"  + {target.name}: {note}")
    return True


def patch(path: pathlib.Path, old: str, new: str, *, note: str) -> bool:
    text = path.read_text()
    if new in text or (MARK in text and old not in text):
        print(f"  = {path.name}: already patched ({note})")
        return False
    if old not in text:
        raise SystemExit(f"  ✗ {path}: anchor not found for {note} — upstream moved, update apply-patches.py")
    path.write_text(text.replace(old, new, 1))
    print(f"  + {path.name}: {note}")
    return True


def patch_pty_build(root: pathlib.Path) -> None:
    """Give the pty helper's build script an android answer.

    `packages/process-daemon` is the rust crate that produces `opencode-pty`. Its build script maps rust targets to zig
    targets for ghostty's VT library and panics on anything it does not know, so android is one line here — plus the NDK
    that ghostty's own build.zig looks for through `ANDROID_NDK_HOME` (set by tools/runtime-android/build-pty.sh).
    """
    build = root / "packages" / "process-daemon" / "build.rs"
    if not build.exists():
        print("  = no packages/process-daemon/build.rs: this tag ships no pty helper")
        return
    patch(
        build,
        '            "aarch64-unknown-linux-musl" => "aarch64-linux-musl",',
        '            "aarch64-unknown-linux-musl" => "aarch64-linux-musl",\n'
        f'            // {MARK}: bionic is its own ABI in Zig, not a glibc flavour.\n'
        '            "aarch64-linux-android" => "aarch64-linux-android",',
        note="ghostty knows the android target",
    )


def main() -> int:
    root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()
    cli = root / "packages" / "cli" / "script"
    build = cli / "build.ts"
    if not build.exists():
        raise SystemExit(f"no packages/cli/script/build.ts under {root}")

    print("patching for android:")
    patch(
        build,
        '  abi?: "musl"',
        '  abi?: "musl" | "android"',
        note="the target type accepts the android libc",
    )
    patch(
        build,
        '  { os: "linux", arch: "x64", abi: "musl", avx2: false },',
        '  { os: "linux", arch: "x64", abi: "musl", avx2: false },\n'
        f'  // {MARK}: bionic is a linux target with a different libc.\n'
        '  { os: "linux", arch: "arm64", abi: "android" },',
        note="the target table gains aarch64-android",
    )
    patch(
        build,
        """  const opencodePty = await resolveOpencodePty({
    platform: item.os,
    arch: item.arch,
    ...(item.os === "linux" ? { libc: item.abi ?? "glibc" } : {}),
  })""",
        f"""  // {MARK}: `@opencode/pty` has no bionic package yet. Three answers, in the order we want them:
  //   1. an upstream `@opencode/pty-linux-arm64-android` (works the day they publish one — no patch change needed);
  //   2. a helper we built ourselves (`tools/runtime-android/build-pty.sh`, path in MESSAGENT_PTY_ANDROID);
  //   3. nothing, said out loud, so the build still produces a runtime whose terminal is disabled instead of failing.
  const ptyAndroid = (() => {{
    if (item.abi !== "android") return undefined
    try {{
      const name = "@opencode/pty-linux-arm64-android"
      const manifest: any = JSON.parse(require("node:fs").readFileSync(pty.resolve(`${{name}}/package.json`), "utf8"))
      const source = pty.resolve(`${{name}}/bin/opencode-pty`)
      return {{ source, version: manifest.version }}
    }} catch {{
      const local = process.env.MESSAGENT_PTY_ANDROID
      if (local && require("node:fs").existsSync(local)) return {{ source: local, version: "messagent-local" }}
      console.warn("runtime-android: no pty helper for android (terminal disabled): " +
        "install @opencode/pty-linux-arm64-android or set MESSAGENT_PTY_ANDROID")
      return undefined
    }}
  }})()
  if (ptyAndroid) {{
    const bytes = await require("node:fs/promises").readFile(ptyAndroid.source)
    ptyAndroid.sha256 = createHash("sha256").update(bytes).digest("hex")
  }}
  const opencodePty =
    item.abi === "android"
      ? ptyAndroid
      : await resolveOpencodePty({{
          platform: item.os,
          arch: item.arch,
          ...(item.os === "linux" ? {{ libc: (item.abi ?? "glibc") as "glibc" | "musl" }} : {{}}),
        }})""",
        note="@opencode/pty: upstream bionic package, our own build, or an explicit skip",
    )
    patch_pty_build(root)

    # `@parcel/watcher` prebuilds are dlopen'ed Node-API addons: there is no bionic package, and an app may not even load a
    # `.node` out of its own storage (S-063). Android therefore takes a JavaScript watcher that polls, copied in as source.
    place(
        HERE / "watcher-polling.ts",
        root / "packages" / "core" / "src" / "filesystem" / "watcher-polling.ts",
        note="the polling watcher android uses instead of a prebuilt binding",
    )
    patch(
        root / "packages" / "core" / "src" / "filesystem" / "watcher-binding.ts",
        'import { createRequire } from "node:module"\n',
        'import { createRequire } from "node:module"\n'
        f'// {MARK}: android resolves the binding it ships as source, not as a package name.\n'
        'import pollingBinding from "./watcher-polling.js"\n',
        note="the binding can reach the polling watcher",
    )
    patch(
        root / "packages" / "core" / "src" / "filesystem" / "watcher-binding.ts",
        """  const libc = typeof OPENCODE_LIBC === "undefined" ? undefined : OPENCODE_LIBC
  return require(""",
        f"""  const libc = typeof OPENCODE_LIBC === "undefined" ? undefined : OPENCODE_LIBC
  // {MARK}: no `@parcel/watcher-*` package targets bionic, so android answers with the polling binding. Callers keep the
  // same subscribe/unsubscribe contract and the same update shape, which is all watcher.ts uses.
  if (libc === "android") return pollingBinding()
  return require(""",
        note="android does not try to require a parcel prebuild",
    )
    # The plugin below replaces watcher-binding.ts with a statically resolvable package name. That is exactly what android
    # cannot have, so for that target the source module answers instead.
    patch(
        build,
        """      build.onLoad({ filter: /filesystem[/\\\\]watcher-binding\\.ts$/ }, () => ({
        contents: `export default () => require(${JSON.stringify(parcelWatcherPackage)})`,
        loader: "js",
      }))""",
        f"""      build.onLoad({{ filter: /filesystem[/\\\\]watcher-binding\\.ts$/ }}, () => {{
        // {MARK}: android's binding is source we ship, so there is no package name to bake in.
        if (item.abi === "android") return
        return {{
          contents: `export default () => require(${{JSON.stringify(parcelWatcherPackage)}})`,
          loader: "js",
        }}
      }})""",
        note="the parcel binding plugin steps aside on android",
    )
    # Measured on the device: bun's android runtime reports `process.platform === "android"`, not "linux". Upstream's
    # backend table therefore had no entry for it and every directory watch ended as "watcher backend not supported" —
    # with or without a binding. bionic is inotify, and the polling binding uses this only as a label.
    patch(
        root / "packages" / "core" / "src" / "filesystem" / "watcher.ts",
        """  if (process.platform === "linux") return "inotify"
}""",
        f"""  if (process.platform === "linux") return "inotify"
  // {MARK}: bun's android runtime is not "linux" to `process.platform`, and without an entry here the directory watch
  // path bails out before it ever touches a binding.
  if (process.platform === "android") return "inotify"
}}""",
        note="android is a directory-watch backend too",
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
