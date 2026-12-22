#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
#
# Build ripgrep (rg) for Android (aarch64/bionic).
#
# Why we build it: the runtime's grep/glob tools, and the explore subagents that use them, execute `rg`. Upstream's
# ripgrep releases have no arm64-android asset and the runtime's platform table reports "unsupported platform for
# ripgrep: arm64-android" instead of running a search. The runtime accepts a prebuilt executable through
# OPENCODE_RIPGREP_PATH before it consults that table, so the APK ships one as `librg.so` next to the runtime.
#
# Pin 15.1.0, not the runtime's 16.0.0 download: ripgrep 16 requires Rust 1.96 while the toolchain this project pins
# is 1.90. Every flag the runtime passes exists in 15.1.0 (--no-config, --json, --files, --glob, --hidden, --fixed-strings,
# --ignore-case), and OPENCODE_RIPGREP_PATH does not check the binary's version. Moving this pin needs the same
# device smoke test as any other runtime helper.
#
#   usage: tools/runtime-android/build-ripgrep.sh [--out DIR]
#
# Environment:
#   RIPGREP_TAG             source tag (default 15.1.0)
#   RIPGREP_SRC             source checkout (default .cache/ripgrep-<tag>)
#   ANDROID_NDK_HOME        NDK r28 root; falls back to ANDROID_SDK_ROOT/ndk/28.*
#   CARGO_HOME, RUSTUP_HOME toolchain overrides accepted by cargo/rustup
set -euo pipefail

# readelf is localised on a non-English host; use one language for the interpreter and LOAD verdicts.
export LC_ALL=C

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# A developer shell often does not export rustup's bin directory; the build should find the pinned toolchain without
# asking for a bespoke PATH. The workspace Cargo home is still used for downloaded crates.
if ! command -v cargo >/dev/null 2>&1 && [ -x "${HOME:-}/.cargo/bin/cargo" ]; then
  export PATH="${HOME}/.cargo/bin:$PATH"
fi
if command -v rustup >/dev/null 2>&1 && ! rustup target list --installed 2>/dev/null | grep -qx aarch64-linux-android; then
  echo "build-ripgrep: rustup target aarch64-linux-android is missing (run: rustup target add aarch64-linux-android)" >&2
  exit 1
fi
TAG="${RIPGREP_TAG:-15.1.0}"
OUT="${OUT:-$ROOT/.cache/runtime-line/artifacts}"
SRC="${RIPGREP_SRC:-$ROOT/.cache/ripgrep-${TAG}}"

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="${2:?--out needs a directory}"; shift 2 ;;
    *) echo "usage: $0 [--out DIR]" >&2; exit 2 ;;
  esac
done

die() { echo "build-ripgrep: $*" >&2; exit 1; }

command -v cargo >/dev/null || die "no cargo (Rust toolchain with the aarch64-linux-android target is required)"
command -v git >/dev/null || die "no git"

NDK="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}"
if [ -z "$NDK" ]; then
  for sdk in "${ANDROID_SDK_ROOT:-}" "${ANDROID_HOME:-}"; do
    [ -n "$sdk" ] || continue
    NDK="$(ls -d "$sdk"/ndk/28.* 2>/dev/null | tail -1 || true)"
    [ -z "$NDK" ] || break
  done
fi
if [ -z "$NDK" ]; then
  NDK="$(ls -d "$ROOT"/../Tools/toolchain/android-sdk/ndk/28.* 2>/dev/null | tail -1 || true)"
fi
[ -n "$NDK" ] && [ -d "$NDK" ] || die "no Android NDK (set ANDROID_NDK_HOME)"

CLANG="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android24-clang"
AR="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-ar"
[ -x "$CLANG" ] || die "no NDK clang at $CLANG"
[ -x "$AR" ] || die "no NDK llvm-ar at $AR"

if [ ! -d "$SRC/.git" ]; then
  mkdir -p "$(dirname "$SRC")"
  git clone --depth 1 --branch "$TAG" https://github.com/BurntSushi/ripgrep "$SRC"
fi
have="$(git -C "$SRC" describe --tags --exact-match 2>/dev/null || true)"
[ "$have" = "$TAG" ] || die "$SRC is not exactly tag $TAG (found ${have:-unknown}); remove it and rerun"

# Keep cargo's registry in the workspace: the host home may be read-only inside this sandbox.
export CARGO_HOME="${CARGO_HOME:-$ROOT/.cache/cargo-home}"
mkdir -p "$CARGO_HOME" "$OUT"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$CLANG"
export CC_aarch64_linux_android="$CLANG"
export AR_aarch64_linux_android="$AR"
export RUSTFLAGS="${RUSTFLAGS:+$RUSTFLAGS }-C link-arg=-Wl,-z,max-page-size=16384"
# The upstream release profile keeps debug info; this is a shipped executable in the APK, not a debugging build.
export CARGO_PROFILE_RELEASE_DEBUG=0
export CARGO_PROFILE_RELEASE_STRIP=symbols

( cd "$SRC" && cargo build --release --target aarch64-linux-android --locked )
BUILT="$SRC/target/aarch64-linux-android/release/rg"
[ -f "$BUILT" ] || die "the build produced no rg binary"
cp "$BUILT" "$OUT/rg-android"
chmod +x "$OUT/rg-android"
python3 "$ROOT/tools/align-elf-tls.py" "$OUT/rg-android"

if command -v readelf >/dev/null 2>&1; then
  interp="$(readelf -lW "$OUT/rg-android" | sed -n 's/.*interpreter: \([^]]*\).*/\1/p' | head -1)"
  [ "$interp" = "/system/bin/linker64" ] || die "built for the wrong platform: interpreter is ${interp:-none}"
  bad=0
  while read -r align; do
    (( align < 0x4000 )) && bad=1
  done < <(readelf -lW "$OUT/rg-android" | awk '$1 == "LOAD" {print $NF}')
  [ "$bad" -eq 0 ] || die "a PT_LOAD segment is aligned below 16 KB"
fi

echo "$OUT/rg-android ($(stat -c%s "$OUT/rg-android") bytes)"
echo "next: tools/stage-runtime.sh stages it as librg.so; the daemon announces OPENCODE_RIPGREP_PATH"
