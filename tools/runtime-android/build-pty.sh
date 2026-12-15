#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
#
# Build `opencode-pty` for Android (aarch64/bionic).
#
# Why we build it: the runtime spawns this helper for every interactive terminal (`POST /api/pty`), and `@opencode/pty`
# publishes darwin/win32/linux-gnu/linux-musl only. Without it the endpoint answers 500 and the in-app terminal is disabled.
#
# The chain is three toolchains, because that is what the crate needs:
#   rust  1.90+ with the `aarch64-linux-android` target  — the crate itself (edition 2024, rust-version 1.90)
#   zig   0.16+                                          — ghostty's VT library, which the crate links statically
#   NDK   r28                                            — clang as the linker, and the sysroot ghostty's build looks for
#
#   usage: tools/runtime-android/build-pty.sh [--out DIR]
#
# Everything is looked up through env vars first, so a CI runner can pin its own copies:
#   OPENCODE_SRC       checkout of the pinned opencode tag (default .cache/runtime-line/opencode-<tag>)
#   CARGO_HOME/RUSTUP_HOME, ZIG (path to the zig binary), ANDROID_NDK_HOME
set -euo pipefail

# The verdict at the end reads `readelf` output, which is localised: on a non-English host "interpreter" arrives
# translated and the sed finds nothing, so a library built for the wrong libc would pass. C messages, once.
export LC_ALL=C

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OPENCODE_TAG="${OPENCODE_TAG:-v2.5.1}"
OPENCODE_SRC="${OPENCODE_SRC:-$ROOT/.cache/runtime-line/opencode-${OPENCODE_TAG}}"
OUT="${OUT:-$ROOT/.cache/runtime-line/artifacts}"
NDK="${ANDROID_NDK_HOME:-$(ls -d "$ROOT"/../.toolchain/android-sdk/ndk/28.* 2>/dev/null | tail -1)}"
ZIG_BIN="${ZIG:-$(command -v zig || true)}"

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="${2:?--out needs a directory}"; shift 2 ;;
    *) echo "usage: $0 [--out DIR]" >&2; exit 2 ;;
  esac
done

die() { echo "build-pty: $*" >&2; exit 1; }
[ -d "$OPENCODE_SRC/packages/process-daemon" ] || die "no packages/process-daemon under $OPENCODE_SRC (clone the tag first)"
[ -n "$NDK" ] && [ -d "$NDK" ] || die "no Android NDK (set ANDROID_NDK_HOME)"
[ -n "$ZIG_BIN" ] || die "no zig on PATH (0.16+, set ZIG=/path/to/zig)"
"$ZIG_BIN" version | grep -qE '^0\.(1[6-9]|[2-9])' || die "zig $("$ZIG_BIN" version) is too old; ghostty needs 0.16+"
command -v cargo >/dev/null || die "no cargo (rustup toolchain 1.90+)"

CLANG="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android24-clang"
[ -x "$CLANG" ] || die "no NDK clang at $CLANG"

export PATH="$(dirname "$ZIG_BIN"):$PATH"
export ANDROID_NDK_HOME="$NDK"
export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-$ROOT/.cache/zig-cache}"
export OPENCODE_ZIG_CPU=baseline
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$CLANG"
export CC_aarch64_linux_android="$CLANG"
export AR_aarch64_linux_android="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-ar"

python3 "$ROOT/tools/runtime-android/apply-patches.py" "$OPENCODE_SRC"

mkdir -p "$OUT"
( cd "$OPENCODE_SRC/packages/process-daemon" \
  && cargo build --release --target aarch64-linux-android -p opencode-pty )

BUILT="$(find "$OPENCODE_SRC/packages/process-daemon/target/aarch64-linux-android/release" -maxdepth 1 -name opencode-pty -type f | head -1)"
[ -n "$BUILT" ] || die "the build produced no opencode-pty binary"
cp "$BUILT" "$OUT/opencode-pty-android"
chmod +x "$OUT/opencode-pty-android"

# Judge it before anyone ships it: an ELF for another libc cannot start on the phone, and that is what the endpoint's 500
# would otherwise be blamed on.
if command -v readelf >/dev/null 2>&1; then
  interp="$(readelf -l "$OUT/opencode-pty-android" | sed -n 's/.*interpreter: \([^]]*\).*/\1/p' | head -1)"
  case "$interp" in
    /system/bin/linker64|"") ;;
    *) die "built for the wrong platform: interpreter is $interp" ;;
  esac
fi
echo "$OUT/opencode-pty-android ($(stat -c%s "$OUT/opencode-pty-android") bytes)"
echo "next: build the runtime with MESSAGENT_PTY_ANDROID=$OUT/opencode-pty-android so it is embedded"
