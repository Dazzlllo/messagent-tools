#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Daily upstream check used by .github/workflows/upstream-watchdog.yml.
# Emits build decisions as GITHUB_OUTPUT key=value lines. No build happens here.
set -euo pipefail
REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
: "${GH_TOKEN:?GH_TOKEN is required}"
API="https://api.github.com"
auth=(-H "Authorization: Bearer ${GH_TOKEN}" -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28")

REL_FILE="$(mktemp)"
trap 'rm -f "$REL_FILE"' EXIT

echo "== upstream opencode =="
OPENCODE_TAG="$(curl -fsS "${auth[@]}" "$API/repos/anomalyco/opencode/releases/latest" | python3 -c '
import json, sys
r = json.load(sys.stdin)
tag = r.get("tag_name", "")
if not tag or r.get("draft") or r.get("prerelease"):
    raise SystemExit("opencode latest release has no usable tag")
print(tag)
')"
echo "  latest $OPENCODE_TAG"

RELEASES="$(curl -fsS "${auth[@]}" "$API/repos/$REPO/releases?per_page=100")"
printf '%s' "$RELEASES" > "$REL_FILE"

BUILD_RUNTIME="$(python3 - "$OPENCODE_TAG" "$REL_FILE" <<'PY'
import json, sys
tag, path = sys.argv[1], sys.argv[2]
version = tag[1:] if tag.startswith('v') else tag
releases = json.load(open(path))
for r in releases:
    if r.get('tag_name') == 'runtime-' + tag and any(
        a.get('name') == 'runtime-' + version + '.tar.gz' for a in r.get('assets', [])
    ):
        print('false')
        break
else:
    print('true')
PY
)"
echo "  build runtime: $BUILD_RUNTIME"

echo "== upstream rootfs (Node version trigger) =="
NODE_SUMS="$(curl -fsSL --max-time 60 https://nodejs.org/dist/latest/SHASUMS256.txt)"
NODE_VERSION="$(python3 - <<PY
import re
text = """$NODE_SUMS"""
m = re.search(r'^[0-9a-f]{64}\s+node-v([0-9][^ ]*)-linux-arm64\.tar\.gz$', text, re.M)
if not m:
    raise SystemExit('no linux-arm64 node archive in SHASUMS256.txt')
print(m.group(1))
PY
)"
FINGERPRINT="$(printf 'node:%s\n' "$NODE_VERSION" | sha256sum | cut -d' ' -f1)"
echo "  node: v$NODE_VERSION"
echo "  node fingerprint: $FINGERPRINT"

EXISTING_NODE_VERSION="$(python3 - "$REL_FILE" <<'PY'
import json, re, sys
releases = json.load(open(sys.argv[1]))
for r in releases:
    tag = r.get('tag_name', '')
    if not tag.startswith('rootfs-archarm-'):
        continue
    if not any(a.get('name', '').startswith('rootfs-archarm-') for a in r.get('assets', [])):
        continue
    m = re.search(r'^Node:\s*v?([0-9][^\s]*)\s*$', r.get('body') or '', re.M)
    print(m.group(1) if m else '')
    break
else:
    print('')
PY
)"
if [ "$EXISTING_NODE_VERSION" = "$NODE_VERSION" ]; then
  BUILD_ROOTFS=false
  ROOTFS_VERSION=""
  echo "  unchanged: latest rootfs already embeds Node v$NODE_VERSION"
else
  BUILD_ROOTFS=true
  ROOTFS_VERSION="$(date -u +%Y.%m.%d)-${FINGERPRINT:0:8}"
  echo "  node changed: ${EXISTING_NODE_VERSION:-none} -> $NODE_VERSION; build rootfs $ROOTFS_VERSION"
fi

emit() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "$1=$2" >> "$GITHUB_OUTPUT"
  else
    echo "$1=$2"
  fi
}
emit opencode_tag "$OPENCODE_TAG"
emit build_runtime "$BUILD_RUNTIME"
emit rootfs_version "$ROOTFS_VERSION"
emit node_version "$NODE_VERSION"
emit rootfs_fingerprint "$FINGERPRINT"
emit build_rootfs "$BUILD_ROOTFS"
