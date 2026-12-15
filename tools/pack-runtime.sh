#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Pack a staged opencode runtime as a release artifact (runtime-<version>.tar.gz).
#
#   usage: tools/pack-runtime.sh <version-dir> <version> [<out-dir>]
#
# <version-dir> is a directory with `bin/opencode` in it — the same shape `messagentd -update-from` installs from, so what is
# published here is exactly what the daemon can verify and switch to.
#
# The app verifies the downloaded archive against GitHub's sha256 digest. No catalog, tree hash or entry JSON is produced:
# the daemon computes whatever it needs after unpacking.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${1:?usage: pack-runtime.sh <version-dir> <version> [<out-dir>]}"
VERSION="${2:?version is required}"
OUT="${3:-$ROOT/dist/runtime}"
[ -x "$SRC/bin/opencode" ] || { echo "no bin/opencode under $SRC" >&2; exit 1; }

mkdir -p "$OUT"
FILE="runtime-$VERSION.tar.gz"
# `-h` dereferences symlinks: a release is bytes, and a phone that downloads it cannot follow a link into someone else's
# /data/app directory. The archive layout is `<version>/bin/opencode`, so unpacking it gives the directory to install from.
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/$VERSION"
cp -rL "$SRC/." "$STAGE/$VERSION/"
tar -czf "$OUT/$FILE" -C "$STAGE" "$VERSION"

SHA="$(sha256sum "$OUT/$FILE" | cut -d' ' -f1)"
BYTES="$(stat -c%s "$OUT/$FILE")"
echo "packed $OUT/$FILE ($((BYTES / 1048576)) MB)" >&2
echo "sha256 $SHA" >&2
