#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Pack a staged opencode runtime as a release artifact, and print its entry for it (JSON on stdout).
#
#   usage: tools/pack-runtime.sh <version-dir> <version> [<out-dir>]
#
# <version-dir> is a directory with `bin/opencode` in it — the same shape `messagentd -update-from` installs from, so what is
# published here is exactly what the daemon can verify and switch to.
#
# Two hashes, on purpose, and they answer different questions:
#
#   sha256 (of the .tar.gz)  what a phone downloads. Checked before anything is unpacked, so a truncated transfer costs a
#                            retry instead of a broken installation.
#   tree                     what the daemon compares against after unpacking (`messagentd -update-version …
#                            -update-sha256 <tree>`). It survives a re-pack: the same tree is the same bytes on disk no
#                            matter how the archive was compressed.
#
# The tree hash is computed the way `tools/pack-sandbox.sh` and `daemon/opencodeslots.HashTree` do: every file, sorted by
# name, `path\0contents`, and a symlink hashed as `path\0link:target` (a version's `bin/opencode` is a symlink into
# nativeLibraryDir, and its target is part of what the tree means).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${1:?usage: pack-runtime.sh <version-dir> <version> [<out-dir>]}"
VERSION="${2:?version is required}"
OUT="${3:-$ROOT/sandbox-bundle/dist}"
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
# Mirrors `opencodeslots.HashTree` exactly: every non-directory entry, sorted, `path\0` + **the bytes `cat` reads**, which
# follows a symlink — a version's `bin/opencode` may be a link into nativeLibraryDir, and the daemon hashes what it reads.
# Two implementations of one hash must agree; `tools/go-test.sh` proves it against `messagentd -hash-tree` on a fixture.
TREE="$(cd "$STAGE/$VERSION" && find . ! -type d | sed 's|^\./||' | LC_ALL=C sort | while read -r f; do
  printf '%s\0' "$f"; cat "$f"
done | sha256sum | cut -d' ' -f1)"

printf '{"kind":"runtime","id":"opencode","version":"%s","file":"%s","sha256":"%s","bytes":%s,"tree":"%s","notes":"opencode runtime for aarch64"}\n' \
  "$VERSION" "$FILE" "$SHA" "$BYTES" "$TREE"
echo "packed $OUT/$FILE ($((BYTES / 1048576)) MB)" >&2
echo "sha256 $SHA" >&2
echo "tree   $TREE" >&2
