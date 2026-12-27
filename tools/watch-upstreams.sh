#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Scheduled upstream check used by .github/workflows/upstream-watchdog.yml.
# Emits build decisions as GITHUB_OUTPUT key=value lines. No build happens here.
set -euo pipefail
REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
: "${GH_TOKEN:?GH_TOKEN is required}"
API="${GITHUB_API_URL:-https://api.github.com}"
auth=(-H "Authorization: Bearer ${GH_TOKEN}" -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28")

# An hourly check must survive a transient DNS failure, reset connection or GeoIP-selected mirror outage. Retry every
# request instead of turning one bad redirect hop into a failed workflow. Callers still set a per-request max-time.
CURL=(curl --fail --silent --show-error --location
  --retry "${WATCH_RETRIES:-3}" --retry-delay "${WATCH_RETRY_DELAY:-5}"
  --retry-max-time "${WATCH_RETRY_MAX_TIME:-180}" --retry-all-errors
  --connect-timeout "${WATCH_CONNECT_TIMEOUT:-15}")

REL_FILE="$(mktemp)"
trap 'rm -f "$REL_FILE"' EXIT

echo "== upstream opencode =="
OPENCODE_TAG="$("${CURL[@]}" --max-time 45 "${auth[@]}" "$API/repos/anomalyco/opencode/releases/latest" | python3 -c '
import json, sys
r = json.load(sys.stdin)
tag = r.get("tag_name", "")
if not tag or r.get("draft") or r.get("prerelease"):
    raise SystemExit("opencode latest release has no usable tag")
print(tag)
')"
echo "  latest $OPENCODE_TAG"

RELEASES="$("${CURL[@]}" --max-time 45 "${auth[@]}" "$API/repos/$REPO/releases?per_page=100")"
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

echo "== upstream rootfs (Node immediate + monthly Arch Linux ARM refresh) =="
ALARM_URL="${ALARM_TARBALL_URL:-http://os.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz}"
# Both official redirectors can send a runner to a GeoIP mirror that is temporarily unreachable. The second entry
# point is another roll of the routing dice; an explicit ALARM_TARBALL_URL replaces the whole list.
ALARM_URLS=("$ALARM_URL")
if [ -z "${ALARM_TARBALL_URL:-}" ]; then
  ALARM_URLS+=("http://mirror.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz")
fi

ALARM_LAST_MODIFIED=""
ALARM_ETAG=""
ALARM_SOURCE=""
for url in "${ALARM_URLS[@]}"; do
  if HEADERS="$("${CURL[@]}" --head --max-time 30 "$url" | tr -d '\r')"; then
    CANDIDATE_LAST_MODIFIED="$(printf '%s\n' "$HEADERS" | grep -i '^last-modified:' | tail -1 | sed 's/^[^:]*: *//' || true)"
    CANDIDATE_ETAG="$(printf '%s\n' "$HEADERS" | grep -i '^etag:' | tail -1 | sed 's/^[^:]*: *//' || true)"
    if [ -n "$CANDIDATE_LAST_MODIFIED$CANDIDATE_ETAG" ]; then
      ALARM_LAST_MODIFIED="$CANDIDATE_LAST_MODIFIED"
      ALARM_ETAG="$CANDIDATE_ETAG"
      ALARM_SOURCE="$url"
      break
    fi
    echo "  $url returned no Last-Modified/ETag" >&2
  else
    echo "  $url is unavailable" >&2
  fi
done
[ -n "$ALARM_LAST_MODIFIED$ALARM_ETAG" ] || {
  echo "Arch Linux ARM headers had no Last-Modified/ETag (tried: ${ALARM_URLS[*]})" >&2
  exit 1
}
echo "  archarm source: $ALARM_SOURCE"

NODE_SUMS_URL="${NODE_SUMS_URL:-https://nodejs.org/dist/latest/SHASUMS256.txt}"
NODE_SUMS="$("${CURL[@]}" --max-time 45 "$NODE_SUMS_URL")"
NODE_VERSION="$(python3 - <<PY
import re
text = """$NODE_SUMS"""
m = re.search(r'^[0-9a-f]{64}\s+node-v([0-9][^ ]*)-linux-arm64\.tar\.gz$', text, re.M)
if not m:
    raise SystemExit('no linux-arm64 node archive in SHASUMS256.txt')
print(m.group(1))
PY
)"
FINGERPRINT="$(printf '%s\n%s\n%s\n' "$ALARM_LAST_MODIFIED" "$ALARM_ETAG" "$NODE_VERSION" | sha256sum | cut -d' ' -f1)"
echo "  archarm Last-Modified: $ALARM_LAST_MODIFIED"
echo "  archarm ETag: $ALARM_ETAG"
echo "  node: v$NODE_VERSION"
echo "  upstream fingerprint: $FINGERPRINT"

ROOTFS_DECISION="$(NODE_VERSION="$NODE_VERSION" FINGERPRINT="$FINGERPRINT" python3 - "$REL_FILE" <<'PY'
import calendar
import json
import os
import re
import sys
from datetime import datetime, timezone

releases = json.load(open(sys.argv[1]))
node = os.environ['NODE_VERSION']
fingerprint = os.environ['FINGERPRINT']

existing = None
for r in releases:
    if r.get('draft'):
        continue
    tag = r.get('tag_name', '')
    if not tag.startswith('rootfs-archarm-'):
        continue
    if not any(a.get('name', '').startswith('rootfs-archarm-') for a in r.get('assets', [])):
        continue
    existing = r
    break

def match(pattern, text):
    m = re.search(pattern, text, re.M)
    return m.group(1) if m else ''

if existing:
    body = existing.get('body') or ''
    existing_node = match(r'^Node:\s*v?([0-9][^\s]*)\s*$', body)
    existing_fp = match(r'^upstream-fingerprint:\s*([0-9a-fA-F]+)\s*$', body).lower()
    raw = existing.get('published_at') or existing.get('created_at') or ''
    try:
        published = datetime.fromisoformat(raw.replace('Z', '+00:00'))
        if published.tzinfo is None:
            published = published.replace(tzinfo=timezone.utc)
    except ValueError:
        published = None
else:
    existing_node = ''
    existing_fp = ''
    published = None

def add_month(dt):
    year = dt.year + int(dt.month == 12)
    month = 1 if dt.month == 12 else dt.month + 1
    day = min(dt.day, calendar.monthrange(year, month)[1])
    return dt.replace(year=year, month=month, day=day)

override = os.environ.get('WATCH_NOW')
if override:
    now = datetime.fromisoformat(override.replace('Z', '+00:00'))
    if now.tzinfo is None:
        now = now.replace(tzinfo=timezone.utc)
else:
    now = datetime.now(timezone.utc)
node_changed = existing is None or existing_node != node
version_changed = existing is None or existing_fp != fingerprint
month_due = published is not None and now >= add_month(published)
build = node_changed or (month_due and version_changed)

if build:
    if node_changed:
        detail = 'build: Node %s -> %s' % (existing_node or 'none', node)
    else:
        detail = 'build: monthly refresh, fingerprint %s -> %s' % (existing_fp[:8], fingerprint[:8])
elif version_changed:
    due = add_month(published).strftime('%Y-%m-%d') if published else 'unknown'
    detail = 'skip: upstream changed, monthly cooldown ends %s' % due
else:
    detail = 'skip: latest rootfs already has this fingerprint (Node and Arch Linux ARM unchanged)'

print('build=%s' % ('true' if build else 'false'))
print('version_changed=%s' % ('true' if version_changed else 'false'))
print('month_due=%s' % ('true' if month_due else 'false'))
print('detail=%s' % detail)
PY
)"

BUILD_ROOTFS=false
ROOTFS_VERSION=""
ROOTFS_DETAIL=""
while IFS='=' read -r key value; do
  case "$key" in
    build) BUILD_ROOTFS="$value" ;;
    detail) ROOTFS_DETAIL="$value" ;;
  esac
done <<< "$ROOTFS_DECISION"
if [ "$BUILD_ROOTFS" = true ]; then
  # Include the UTC build time so a same-day Node rebuild still sorts after the rootfs it replaces.
  ROOTFS_VERSION="$(date -u +%Y.%m.%d.%H%M)-${FINGERPRINT:0:8}"
fi
echo "  $ROOTFS_DETAIL"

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
