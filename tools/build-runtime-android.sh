#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
#
# Build the agent runtime for Android (aarch64/bionic) ourselves.
#
# Why this exists: the runtime the phone runs is an **Android** build. Upstream publishes Linux/macOS/Windows only, and the
# community line that produced our 2.3.2 stopped there. Bun has shipped `bun-linux-aarch64-android` since 1.4.0 and
# `bun build --compile` accepts an android target, so the missing piece is a build we own, pinned and repeatable.
#
# Two pins, both on purpose:
#   OPENCODE_TAG — the runtime's behaviour is a contract our client is written against (`contracts/opencode-openapi.json`).
#                  Moving it is a version decision that needs the device checklist in README.md, not a side effect of
#                  running the script.
#   BUN_VERSION  — `--compile` embeds the bun runtime of that exact version; a different host bun produces a binary that
#                  expects a different standalone format (upstream moved the module-graph stride between 1.3.x and 1.4.x).
#
#   usage: tools/build-runtime-android.sh [--dry-run] [--out DIR]
#
# Prerequisites on the build host (a normal x86_64 or aarch64 Linux box):
#   bun (the pinned version), git, python3, tar, sha256sum; Rust 1.90 with the aarch64-linux-android target and NDK r28
#   for the ripgrep step, unless RIPGREP_ANDROID supplies a prebuilt executable. The phone-side smoke test happens on a
#   device, not here.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Pins. Bump them only together with the device checklist in README.md, so the pair that ships is the pair that was
# checked.
OPENCODE_TAG="${OPENCODE_TAG:-v2.5.1}"
BUN_VERSION="${BUN_VERSION:-1.4.5}"
ANDROID_TARGET="bun-linux-aarch64-android"

OUT="${ROOT}/.cache/runtime-line"
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --out) OUT="${2:?--out needs a directory}"; shift 2 ;;
    *) echo "usage: $0 [--dry-run] [--out DIR]" >&2; exit 2 ;;
  esac
done

SRC="${OUT}/opencode-${OPENCODE_TAG}"
STAGE="${OUT}/stage"
ARTIFACTS="${OUT}/artifacts"

plan() {
  cat <<EOF
runtime line
  opencode tag : ${OPENCODE_TAG}
  bun (host)   : ${BUN_VERSION}
  compile target: ${ANDROID_TARGET}
  source        : ${SRC}
  stage         : ${STAGE}/${OPENCODE_TAG#v}/bin/opencode
  artifacts     : ${ARTIFACTS}

steps
  1. git clone --depth 1 --branch ${OPENCODE_TAG} https://github.com/anomalyco/opencode
  2. bun install --frozen-lockfile            (inside the clone)
  3. apply our android patches to the checkout (tools/runtime-android/apply-patches.py)
  4. bun run script/build.ts with OPENCODE_TARGET=linux-arm64-android -> bin/opencode
  5. verify the binary is an Android PIE: interpreter /system/bin/linker64
  6. stage Android ripgrep as bin/rg (prebuilt RIPGREP_ANDROID or tools/runtime-android/build-ripgrep.sh)
  7. tools/pack-runtime.sh stage <version>     -> runtime-<version>.tar.gz
  8. publish it as a release asset (GitHub supplies its sha256 digest)
EOF
}

if [ "$DRY_RUN" -eq 1 ]; then
  plan
  exit 0
fi

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing $1 (see the header)" >&2; exit 1; }; }
need git; need bun; need python3; need tar; need sha256sum

have="$(bun --version 2>/dev/null || true)"
if [ "${have}" != "${BUN_VERSION}" ]; then
  echo "bun is ${have:-absent}, this line pins ${BUN_VERSION}; install that version (bun upgrade --canary is not it)" >&2
  exit 1
fi

mkdir -p "${OUT}" "${ARTIFACTS}"
if [ ! -d "${SRC}/.git" ]; then
  git clone --depth 1 --branch "${OPENCODE_TAG}" https://github.com/anomalyco/opencode "${SRC}"
else
  git -C "${SRC}" fetch --depth 1 origin "refs/tags/${OPENCODE_TAG}" && git -C "${SRC}" checkout -q FETCH_HEAD
fi

( cd "${SRC}" && bun install --frozen-lockfile )

VERSION="${OPENCODE_TAG#v}"
BIN="${STAGE}/${VERSION}/bin/opencode"
rm -rf "${STAGE}"; mkdir -p "$(dirname "${BIN}")"

# The android answer for the target table, the pty dependency and anything else upstream does not carry (idempotent).
python3 "${ROOT}/tools/runtime-android/apply-patches.py" "${SRC}"

# Build through upstream's own script: it injects the virtual asset modules (`virtual:opencode-app-assets`, the models
# snapshot, the pty/ripgrep plugins) that a bare `bun build` cannot resolve.
#
# BUN_COMPILE_RELEASE makes the script fetch the android bun runtime for the compile step; bun's own download failed with
# `ConnectionClosed` here, so the script seeds that cache from a release asset when it is missing.
BUNREL="bun-v${BUN_VERSION}"
CACHE="${SRC}/packages/cli/dist/.bun/${BUNREL}/bun-linux-aarch64-android"
if [ ! -x "${CACHE}/bun" ]; then
  mkdir -p "$(dirname "${CACHE}")"
  curl -fsSL -o "${OUT}/${BUNREL}-android.zip" \
    "https://github.com/oven-sh/bun/releases/download/${BUNREL}/bun-linux-aarch64-android.zip"
  ( cd "$(dirname "${CACHE}")" && python3 -c "import zipfile,sys; zipfile.ZipFile(sys.argv[1]).extractall('.')" "${OUT}/${BUNREL}-android.zip" )
fi

# `OPENCODE_VERSION`/`OPENCODE_CHANNEL` are what the runtime reports about itself (`/api/info`, `--version`) and what the
# release version calls the slot. Without them a build of the pinned tag calls itself `0.0.0-detached-<timestamp>`, which is a
# name no release line can roll back to.
( cd "${SRC}/packages/cli" \
  && OPENCODE_TARGET=linux-arm64-android BUN_COMPILE_RELEASE="${BUNREL}" \
     OPENCODE_VERSION="${OPENCODE_TAG#v}" OPENCODE_CHANNEL=latest \
     bun run script/build.ts --skip-web-ui --skip-ripgrep )

BUILT="$(find "${SRC}/packages/cli/dist" -path '*linux-arm64-android/bin/opencode' -type f | head -1)"
[ -n "${BUILT}" ] || { echo "the build produced no android binary (see the log above)" >&2; exit 1; }
cp "${BUILT}" "${BIN}"
echo "built: ${BUILT} ($(stat -c%s "${BIN}") bytes)" >&2

# Judge the artifact before anything ships: an ELF for the wrong interpreter is a download that cannot run, and finding
# that out on the phone costs a release.
if command -v readelf >/dev/null 2>&1; then
  interp="$(readelf -l "${BIN}" 2>/dev/null | sed -n 's/.*interpreter: \([^]]*\).*/\1/p' | head -1)"
  case "${interp}" in
    /system/bin/linker64) ;;
    "") echo "warning: no PT_INTERP found; it may be static — check on a device before publishing" >&2 ;;
    *) echo "refusing: interpreter is ${interp}, not /system/bin/linker64" >&2; exit 1 ;;
  esac
fi

# A runtime bundle may embed the pty helper; extract it when present. Android builds normally have none embedded; the
# app stages the Android helper separately (tools/stage-runtime.sh in the app repository).
python3 "${ROOT}/tools/extract-embedded-pty.py" "${BIN}" "${STAGE}/${VERSION}/bin/opencode-pty" 2>/dev/null || \
  echo "note: this build embeds no pty helper; the app stages the Android helper separately (README.md)" >&2

# Ripgrep is part of the runtime package, not a separate APK asset: a runtime hot update can then change the search
# backend too. The daemon's fixed launcher runs this file through the system linker (or directly for the bundled seed).
RG="${RIPGREP_ANDROID:-}"
if [ -z "${RG}" ] || [ ! -x "${RG}" ]; then
  bash "${ROOT}/tools/runtime-android/build-ripgrep.sh" --out "${OUT}/artifacts"
  RG="${OUT}/artifacts/rg-android"
fi
[ -x "${RG}" ] || { echo "no android ripgrep to stage in the runtime" >&2; exit 1; }
cp "${RG}" "${STAGE}/${VERSION}/bin/rg"
chmod +x "${STAGE}/${VERSION}/bin/rg"
echo "rg: ${STAGE}/${VERSION}/bin/rg ($(stat -c%s "${STAGE}/${VERSION}/bin/rg") bytes)" >&2

bash "${ROOT}/tools/pack-runtime.sh" "${STAGE}/${VERSION}" "${VERSION}" "${ARTIFACTS}" >/dev/null
echo "next: publish runtime-<version>.tar.gz as a release asset and run the device regression list in README.md" >&2
