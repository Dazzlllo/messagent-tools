#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Pack a directory into a Linux-sandbox bundle: a `sandbox.json` manifest next to the payload, with the payload's
# sha256 — the exact value `sandboxpkg.Install` verifies on the phone.
#
# Why a bundle at all: the sandbox is an external, on-demand environment, not part of the APK. It is installed
# into the app's own storage and spoken to over MCP as a separate process. This script is the packer half; the daemon
# is the installer half (`-sandbox-install <dir>`).
#
#   usage: tools/pack-sandbox.sh <bundle-dir> [version]
#
# The bundle directory must already contain the payload AND the MCP server entry point (any executable: a script, a
# static binary, a launcher that execs proot). If it has no sandbox.json, one is written with `command` from -c and
# the computed hash; if it has one, the hash is refreshed and the requested `version` is written over whatever the
# manifest carried (command/env/notes are preserved).
#
# Why the argument wins over the manifest: the caller knows which release this is. A manifest whose version silently
# stayed at the previous one produced an archive that the daemon refuses — "version \"2026.7\" is already installed" —
# while the published release metadata advertised 2026.8. The two halves disagreed, and the phone believed the daemon.
set -euo pipefail
DIR="${1:?usage: pack-sandbox.sh <bundle-dir> [version]}"
DIR="$(cd "$DIR" && pwd)"
VERSION="${2:-$(date -u +%Y.%m.%d)}"
ENTRY="${SB_ENTRY:-bin/launch.sh}"
ID="${SB_ID:-linux-sandbox}"
# The argv opencode will spawn. Default: run the entry directly (only possible where the platform allows executing
# from app storage). On Android the entry has to be an allowed interpreter, e.g.
#   SB_COMMAND='["/system/bin/sh","${BUNDLE}/bin/server.sh"]'
COMMAND="${SB_COMMAND:-[\"$ENTRY\"]}"

[ -d "$DIR" ] || { echo "not a directory: $DIR"; exit 1; }
[ -x "$DIR/$ENTRY" ] || { echo "bundle has no executable entry point: $DIR/$ENTRY (set SB_ENTRY)"; exit 1; }

# Payload hash: every file or symlink except the root manifest, sorted by path bytes. Files hash path + NUL + bytes;
# symlinks hash path + NUL + "link:" + target. Mirrors sandboxpkg.bundleHash, including the link encoding.
hash_payload() {
  ( cd "$DIR" && find . \( -type f -o -type l \) ! -path './sandbox.json' | sed 's|^\./||' | LC_ALL=C sort | \
      while IFS= read -r f; do
        if [ -L "$f" ]; then
          printf '%s\0link:%s' "$f" "$(readlink "$f")"
        else
          printf '%s\0' "$f"; cat "$f"
        fi
      done | sha256sum | cut -d' ' -f1 )
}

HASH="$(hash_payload)"
MANIFEST="$DIR/sandbox.json"
if [ -f "$MANIFEST" ]; then
  python3 - "$MANIFEST" "$HASH" "$VERSION" <<'PY'
import json, sys
path, digest, version = sys.argv[1], sys.argv[2], sys.argv[3]
doc = json.load(open(path))
doc["sha256"] = digest
doc["version"] = version
json.dump(doc, open(path, "w"), indent=2, ensure_ascii=False)
open(path, "a").write("\n")
PY
else
  python3 - "$MANIFEST" "$ID" "$VERSION" "$HASH" "$COMMAND" <<'PY'
import json, sys
path, ident, version, digest, command = sys.argv[1:6]
doc = {
    "schema": 2,
    "id": ident,
    "version": version,
    "sha256": digest,
    "command": json.loads(command),
    "env": {"SB_ROOT": "/root/work"},
    "notes": "Linux sandbox bundle — installed on demand, mounted outside the APK",
}
json.dump(doc, open(path, "w"), indent=2, ensure_ascii=False)
open(path, "a").write("\n")
PY
fi

echo "bundle: $DIR"
echo "  version: $VERSION"
echo "  sha256:  $HASH"
echo "  argv:    $COMMAND"
echo "install on the phone:  messagentd -root <app files>/opencode -sandbox-install <dir>"
