#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Pack the Linux userland MCP server into an installable sandbox bundle.
#
#   usage: sandbox-bundle/build.sh [version]
#
# Output: `sandbox-bundle/dist/linux-sandbox-<version>.tar.gz`, containing `sandbox.json` (with the payload's sha256 —
# the value the daemon verifies), the MCP server and the two privileged-launch scripts.
#
# Why the sources are not packed in place: `pack-sandbox.sh` rewrites `sandbox.json` with the computed hash, and a
# manifest that is rewritten inside the working tree shows up as a diff after every build.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
VERSION="${1:-2026.1}"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

mkdir -p "$STAGE/bin" "$STAGE/tmp/shm" "$HERE/dist"
cp "$HERE/sandbox.json" "$HERE/server.mjs" "$STAGE/"
cp "$HERE/bin/root-launch.sh" "$HERE/bin/root-inner.sh" "$STAGE/bin/"
chmod 755 "$STAGE/bin/root-launch.sh" "$STAGE/bin/root-inner.sh"

# The packer computes the payload hash and writes it into the manifest, in the staging copy only.
SB_ENTRY=bin/root-launch.sh SB_COMMAND='[]' bash "$ROOT/tools/pack-sandbox.sh" "$STAGE" "$VERSION" >/dev/null

OUT="$HERE/dist/linux-sandbox-$VERSION.tar.gz"
tar -czf "$OUT" -C "$STAGE" .
echo "bundle: $OUT"
echo "  sha256: $(sha256sum "$OUT" | cut -d' ' -f1)"
echo "  install: messagentd -root <files>/opencode -sandbox-install <unpacked dir>"
