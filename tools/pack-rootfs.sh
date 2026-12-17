#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Pack a root filesystem directory into the archive the app installs:
# rootfs-<id>-<version>.tar.gz, `.` at the archive root, fixed owner/mtime, symlinks preserved.
set -euo pipefail
DIR="${1:?usage: pack-rootfs.sh <rootfs-dir> <id> <version> [out-dir]}"
ID="${2:?id is required (e.g. archarm)}"
VERSION="${3:?version is required (e.g. 2026.12.17.0945)}"
OUT="${4:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/dist/rootfs}"
DIR="$(cd "$DIR" && pwd)"
[ -d "$DIR" ] || { echo "not a directory: $DIR" >&2; exit 1; }
mkdir -p "$OUT"
FILE="$OUT/rootfs-$ID-$VERSION.tar.gz"
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime='@0' -czf "$FILE" -C "$DIR" .
SHA="$(sha256sum "$FILE" | cut -d' ' -f1)"
BYTES="$(stat -c%s "$FILE")"
echo "packed $FILE ($((BYTES / 1048576)) MB)" >&2
echo "sha256 $SHA" >&2
