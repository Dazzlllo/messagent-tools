#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Daily upstream check used by .github/workflows/upstream-watchdog.yml.
# Emits build decisions as GITHUB_OUTPUT key=value lines. No build happens here.
set -euo pipefail
REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
: "${GH_TOKEN:?GH_TOKEN is required}"
API="https://api.github.com"
auth=(-H "Authorization: Bearer ${GH_TOKEN}" -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28")
ALARM_URL="${ALARM_TARBALL_URL:-http://os.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz}"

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

echo "== upstream rootfs =="
HEADERS="$(curl -sIL --max-time 60 "$ALARM_URL" | tr -d '\r')"
ALARM_LAST_MODIFIED="$(printf '%s\n' "$HEADERS" | grep -i '^last-modified:' | tail -1 | sed 's/^[^:]*: *//')"
ALARM_ETAG="$(printf '%s\n' "$HEADERS" | grep -i '^etag:' | tail -1 | sed 's/^[^:]*: *//')"
[ -n "$ALARM_LAST_MODIFIED$ALARM_ETAG" ] || { echo "Arch Linux ARM headers had no Last-Modified/ETag" >&2; exit 1; }

NODE_SUMS="$(curl -fsSL --max-time 60 https://nodejs.org/dist/latest/SHASUMS256.txt)"
NODE_INFO="$(python3 - <<PY
import re
text = '''$NODE_SUMS'''
m = re.search(r'^([0-9a-f]{64})\s+node-v([0-9][^ ]*)-linux-arm64\.tar\.gz$', text, re.M)
if not m:
    raise SystemExit('no linux-arm64 node archive in SHASUMS256.txt')
print(m.group(2), m.group(1))
PY
)"
NODE_VERSION="${NODE_INFO%% *}"
NODE_SHA="${NODE_INFO##* }"
FINGERPRINT="$(printf '%s\n%s\n%s\n' "$ALARM_LAST_MODIFIED" "$ALARM_ETAG" "$NODE_VERSION" | sha256sum | cut -d' ' -f1)"
echo "  archarm Last-Modified: $ALARM_LAST_MODIFIED"
echo "  archarm ETag: $ALARM_ETAG"
echo "  node: v$NODE_VERSION"
echo "  fingerprint: $FINGERPRINT"

EXISTING_FINGERPRINT="$(python3 - "$REL_FILE" <<'PY'
import json, re, sys
releases = json.load(open(sys.argv[1]))
for r in releases:
    tag = r.get('tag_name', '')
    if not tag.startswith('rootfs-archarm-'):
        continue
    if not any(a.get('name', '').startswith('rootfs-archarm-') for a in r.get('assets', [])):
        continue
    m = re.search(r'^upstream-fingerprint:\s*([0-9a-f]+)\s*$', r.get('body') or '', re.M)
    print(m.group(1) if m else '')
    break
else:
    print('')
PY
)"
if [ "$EXISTING_FINGERPRINT" = "$FINGERPRINT" ]; then
  BUILD_ROOTFS=false
  ROOTFS_VERSION=""
  echo "  unchanged (latest rootfs already has this fingerprint)"
else
  BUILD_ROOTFS=true
  ROOTFS_VERSION="$(date -u +%Y.%m.%d)-${FINGERPRINT:0:8}"
  echo "  build rootfs: $ROOTFS_VERSION"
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
