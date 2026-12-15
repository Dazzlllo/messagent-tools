#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
#
# Build `bun-pty`'s native library for Android (aarch64/bionic).
#
# Why we build it: `POST /api/pty` has two native layers, not one. The first is `opencode-pty`, the helper the runtime
# spawns for every terminal (tools/runtime-android/build-pty.sh). The second is `bun-pty`, the library the runtime
# *itself* dlopens to hold the pty pair — and it publishes glibc/musl builds only, so on bionic `dlopen` fails and the
# endpoint answers 500 with an error that names neither layer ("undefined is not an object (evaluating 'i.symbols')",
# from `bun:ffi` reading a symbol table that was never loaded).
#
# `bun-pty` looks for `BUN_PTY_LIB` before anything it embeds, so an Android build of the same library, installed next
# to the runtime in nativeLibraryDir, is the whole fix — the same shape as `OPENCODE_PTY_BIN` on the layer above.
#
# One transitive crate predates Android being a target: `termios` 0.2.2 (via portable-pty -> serial) gates its OS layer
# on `target_os = "linux"`. tools/runtime-android/vendor/termios carries the two-line fix and
# apply-bun-pty-patches.py points the build at it, so the only source that differs from upstream is that crate.
#
#   usage: tools/runtime-android/build-bun-pty.sh [--out DIR]
#
# Env:
#   BUN_PTY_VERSION    the exact `bun-pty` version the pinned runtime asks for (default 0.4.11; gate 10 cross-checks it
#                      against the runtime checkout, because the symbols and the JS that calls them ship together)
#   BUN_PTY_SRC        an existing bun-pty checkout (default .cache/runtime-line/bun-pty-v<version>)
#   CARGO_HOME/RUSTUP_HOME, ANDROID_NDK_HOME
set -euo pipefail

# The judges below read `readelf` output, which is localised: on a non-English host the field names arrive translated and
# every grep silently matches nothing, which is worse than failing. Ask for C messages once, here.
export LC_ALL=C

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUN_PTY_VERSION="${BUN_PTY_VERSION:-0.4.11}"
SRC="${BUN_PTY_SRC:-$ROOT/.cache/runtime-line/bun-pty-v${BUN_PTY_VERSION}}"
OUT="${OUT:-$ROOT/.cache/runtime-line/artifacts}"
NDK="${ANDROID_NDK_HOME:-$(ls -d "$ROOT"/../.toolchain/android-sdk/ndk/28.* 2>/dev/null | tail -1)}"

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="${2:?--out needs a directory}"; shift 2 ;;
    *) echo "usage: $0 [--out DIR]" >&2; exit 2 ;;
  esac
done

die() { echo "build-bun-pty: $*" >&2; exit 1; }
[ -n "$NDK" ] && [ -d "$NDK" ] || die "no Android NDK (set ANDROID_NDK_HOME)"
command -v cargo >/dev/null || die "no cargo (rustup toolchain 1.90+)"

CLANG="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android24-clang"
[ -x "$CLANG" ] || die "no NDK clang at $CLANG"

# The checkout is a cache artifact, so fetch it here instead of making the caller remember a second clone step. `--depth
# 1 --branch` keeps it to the tag the runtime pinned.
if [ ! -d "$SRC/rust-pty" ]; then
  git clone --depth 1 --branch "v${BUN_PTY_VERSION}" https://github.com/sursaone/bun-pty "$SRC" \
    || die "could not clone bun-pty v${BUN_PTY_VERSION}"
fi

python3 "$ROOT/tools/runtime-android/apply-bun-pty-patches.py" "$SRC"

export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$CLANG"
export CC_aarch64_linux_android="$CLANG"
export AR_aarch64_linux_android="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-ar"

mkdir -p "$OUT"
( cd "$SRC/rust-pty" && cargo build --release --target aarch64-linux-android )

BUILT="$SRC/rust-pty/target/aarch64-linux-android/release/librust_pty.so"
[ -f "$BUILT" ] || die "the build produced no librust_pty.so"
cp "$BUILT" "$OUT/librust-pty-android.so"
chmod 0644 "$OUT/librust-pty-android.so"
LIB="$OUT/librust-pty-android.so"

# Judge it here, because every failure below shows up on the phone as the same 500 the layer above produces:
#   1. it is an aarch64 Android object (a glibc build links libc.so.6 and cannot be loaded at all);
#   2. it needs only libraries bionic has, unversioned — the name is the check, since that is what the linker resolves;
#   3. it exports the eight symbols `bun-pty`'s JS passes to `dlopen`, so a version bump cannot silently ship a library
#      with the wrong surface;
#   4. every strong undefined symbol is one the NDK stub for the same API level provides (weak ones may stay missing:
#      rust's std probes `getrandom` that way and falls back to /dev/urandom).
command -v readelf >/dev/null 2>&1 || { echo "warn: no readelf, judges skipped" >&2; echo "$LIB"; exit 0; }

readelf -h "$LIB" | grep -q "Machine: *AArch64" || die "not an aarch64 object: $(readelf -h "$LIB" | sed -n 's/.*Machine: *//p')"
readelf -h "$LIB" | grep -q "Type: *DYN" || die "not a shared object: $(readelf -h "$LIB" | sed -n 's/.*Type: *//p')"
if readelf -l "$LIB" | grep -q INTERP; then
  die "this is an executable, not a library (it has an interpreter)"
fi

# Android 15+ devices exist with 16 KB pages, and a library whose segments are aligned for 4 KB cannot be loaded there.
# The NDK defaults to the larger alignment, so this judge is about the day someone links it with something else.
aligns="$(readelf -lW "$LIB" | awk '$1=="LOAD"{print $NF}' | sort -u)"
for align in $aligns; do
  [ "$((align))" -ge 16384 ] || die "a LOAD segment is aligned to $align bytes, less than a 16 KB page"
done

needed="$(readelf -d "$LIB" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')"
for lib in $needed; do
  case "$lib" in
    libc.so|libdl.so|libm.so|liblog.so) ;;
    *) die "needs $lib, which bionic does not provide under that name (a glibc build?)" ;;
  esac
done

exported="$(readelf --dyn-syms -W "$LIB" | grep -oE '\bbun_pty_[a-z_]+' | sort -u)"
for sym in bun_pty_spawn bun_pty_write bun_pty_read bun_pty_resize bun_pty_kill bun_pty_get_pid bun_pty_get_exit_code bun_pty_close; do
  grep -qx "$sym" <<<"$exported" || die "missing exported symbol $sym (wrong bun-pty version?)"
done

NM="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-nm"
if [ -x "$NM" ]; then
  stubs="$(for l in libc.so libdl.so libm.so; do
    "$NM" -D --defined-only "$NDK/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/lib/aarch64-linux-android/24/$l" 2>/dev/null
  done | awk 'NF{print $NF}' | sed 's/@.*//' | sort -u)"
  # `llvm-nm` distinguishes a strong reference (`U`) from a weak one (`w`), which is the distinction that matters: a
  # missing weak symbol resolves to null and the code that probes it copes, while a missing strong one stops `dlopen`.
  strong="$("$NM" -D --undefined-only "$LIB" | awk '$1=="U"{print $NF}' | sed 's/@.*//' | sort -u)"
  missing="$(comm -23 <(printf '%s\n' "$strong") <(printf '%s\n' "$stubs") | grep -E '^[A-Za-z_][A-Za-z0-9_]*$' || true)"
  [ -z "$missing" ] || die "undefined and not in the API 24 stubs: $(tr '\n' ' ' <<<"$missing")"
fi

echo "$LIB ($(stat -c%s "$LIB") bytes, $(wc -w <<<"$needed") needed: $(tr '\n' ' ' <<<"$needed"))"
echo "next: tools/stage-runtime.sh stages it as librust_pty.so, and the daemon exports BUN_PTY_LIB for it"
