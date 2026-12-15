#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Build an Arch Linux ARM aarch64 rootfs with the current Node official Linux/arm64 build embedded
# at /opt/node-runtime and exposed at /usr/local/bin/{node,npm,npx}. No root/chroot/pacman is needed.
#
#   usage: tools/build-rootfs-archarm.sh --version <ver> [--node-version <ver>] [--out DIR] [--work DIR]
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION=""
NODE_VERSION=""
OUT="$ROOT/dist/rootfs"
WORK="${WORK:-$ROOT/.cache/rootfs}"
ALARM_URL="${ALARM_TARBALL_URL:-http://os.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz}"
while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION="${2:?}"; shift 2 ;;
    --node-version) NODE_VERSION="${2:?}"; shift 2 ;;
    --out) OUT="${2:?}"; shift 2 ;;
    --work) WORK="${2:?}"; shift 2 ;;
    -h|--help) sed -n '2,8p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "usage: $0 --version <ver> [--node-version <ver>] [--out DIR] [--work DIR]" >&2; exit 2 ;;
  esac
done
[ -n "$VERSION" ] || { echo "--version is required" >&2; exit 2; }
case "$VERSION" in */*|*' '*) echo "invalid version: $VERSION" >&2; exit 2 ;; esac

mkdir -p "$WORK" "$OUT"
SUMS="$WORK/SHASUMS256.txt"
curl -fsSL --retry 3 https://nodejs.org/dist/latest/SHASUMS256.txt -o "$SUMS"
if [ -z "$NODE_VERSION" ]; then
  NODE_VERSION="$(python3 - "$SUMS" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
m = re.search(r'^([0-9a-f]{64})\s+node-v([0-9][^ ]*)-linux-arm64\.tar\.gz$', text, re.M)
if not m:
    raise SystemExit('no linux-arm64 node archive in SHASUMS256.txt')
print(m.group(1) + ' ' + m.group(2))
PY
)"
  NODE_SHA="${NODE_VERSION%% *}"
  NODE_VERSION="${NODE_VERSION##* }"
else
  NODE_SHA="$(python3 - "$SUMS" "$NODE_VERSION" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
m = re.search(r'^([0-9a-f]{64})\s+node-v' + re.escape(sys.argv[2]) + r'-linux-arm64\.tar\.gz$', text, re.M)
if not m:
    raise SystemExit('no linux-arm64 node archive for ' + sys.argv[2])
print(m.group(1))
PY
)"
fi
echo "rootfs: Arch Linux ARM + Node v${NODE_VERSION}"

ALARM_TGZ="$WORK/ArchLinuxARM-aarch64-latest.tar.gz"
NODE_TGZ="$WORK/node-v${NODE_VERSION}-linux-arm64.tar.gz"
[ -s "$ALARM_TGZ" ] || curl -fL --retry 3 --retry-delay 5 -o "$ALARM_TGZ" "$ALARM_URL"
if [ ! -s "$NODE_TGZ" ]; then
  curl -fL --retry 3 -o "$NODE_TGZ" "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-arm64.tar.gz"
fi
echo "$NODE_SHA  $NODE_TGZ" | sha256sum -c -

ROOTFS="$WORK/rootfs"
rm -rf "$ROOTFS" "$WORK/node"
mkdir -p "$ROOTFS" "$WORK/node"
# --delay-directory-restore keeps read-only directories (e.g. ca-certificates/extracted) from blocking later files.
tar xzf "$ALARM_TGZ" -C "$ROOTFS" --delay-directory-restore
tar xzf "$NODE_TGZ" -C "$WORK/node"
NODE_DIR="$(find "$WORK/node" -maxdepth 1 -mindepth 1 -type d -name 'node-v*-linux-arm64' | head -1)"
[ -n "$NODE_DIR" ] || { echo "Node archive has no node-v*-linux-arm64 directory" >&2; exit 1; }

# Trim only things a container does not use at runtime. Keep /usr/include and all shared libraries so the
# base can still install development tooling and survive rolling updates; glibc/linux/systemd are pinned below.
rm -rf \
  "$ROOTFS/boot" "$ROOTFS/usr/lib/modules" "$ROOTFS/usr/lib/firmware" \
  "$ROOTFS/usr/share/doc" "$ROOTFS/usr/share/man" "$ROOTFS/usr/share/info" \
  "$ROOTFS/usr/share/locale" "$ROOTFS/usr/share/i18n" "$ROOTFS/usr/share/vim" \
  "$ROOTFS/usr/share/gir-1.0" "$ROOTFS/usr/lib/systemd" "$ROOTFS/usr/lib/udev" \
  "$ROOTFS/usr/lib/security" "$ROOTFS/usr/lib/xtables" "$ROOTFS/usr/share/hwdata"
rm -rf "$ROOTFS/var/cache/pacman/pkg"/* 2>/dev/null || true
find "$ROOTFS/usr/lib" -name '*.a' -delete 2>/dev/null || true

mkdir -p "$ROOTFS/opt/node-runtime" "$ROOTFS/opt/node" "$ROOTFS/usr/local/bin" \
         "$ROOTFS/root" "$ROOTFS/tmp" "$ROOTFS/var/cache/pacman/pkg" "$ROOTFS/var/lib/pacman"
cp -a "$NODE_DIR"/. "$ROOTFS/opt/node-runtime/"
rm -f "$ROOTFS/usr/local/bin/node" "$ROOTFS/usr/local/bin/npm" "$ROOTFS/usr/local/bin/npx" "$ROOTFS/usr/local/bin/corepack"
ln -s /opt/node-runtime/bin/node "$ROOTFS/usr/local/bin/node"
ln -s /opt/node-runtime/bin/npm "$ROOTFS/usr/local/bin/npm"
ln -s /opt/node-runtime/bin/npx "$ROOTFS/usr/local/bin/npx"
if [ -x "$ROOTFS/opt/node-runtime/bin/corepack" ]; then
  ln -s /opt/node-runtime/bin/corepack "$ROOTFS/usr/local/bin/corepack"
fi

# Roll through the container safely: keep glibc/kernel/systemd ABI pinned and stop updates from re-extracting trimmed
# docs/locales. DisableSandbox and CheckSpace are proot compatibility settings (pacman has no Landlock and cannot
# resolve cachedir mount points under proot's /proc). HoldPkg already defaults to "pacman glibc" upstream and is left
# untouched; mirrorlist is also left as the distribution ships it.
python3 - "$ROOTFS/etc/pacman.conf" <<'PACMANCFG'
import sys
path = sys.argv[1]
lines = open(path, encoding='utf-8').read().splitlines()
drop = ("IgnorePkg", "NoExtract", "DisableSandbox", "CheckSpace", "#CheckSpace")
insert = [
    "DisableSandbox",
    "#CheckSpace   # proot cannot resolve cachedir mount points from /proc",
    "IgnorePkg = glibc linux-aarch64 linux-api-headers systemd systemd-libs",
    "NoExtract = usr/share/man/* usr/share/doc/* usr/share/locale/* usr/share/info/* usr/share/i18n/*",
]
out = []
for line in lines:
    if line.strip().startswith(drop):
        continue
    out.append(line)
    if line.strip() == "[options]":
        out.extend(insert)
if not any(l.strip() == "[options]" for l in out):
    out = ["[options]"] + insert + out
open(path, "w", encoding="utf-8").write("\n".join(out) + "\n")
PACMANCFG

# proot/chroot has no netd; use a static resolver inside the guest.
rm -f "$ROOTFS/etc/resolv.conf"
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$ROOTFS/etc/resolv.conf"

chmod -R a+rX "$ROOTFS"
find "$ROOTFS" -type f -perm /6000 -exec chmod ug-s {} + 2>/dev/null || true
bash "$ROOT/tools/pack-rootfs.sh" "$ROOTFS" archarm "$VERSION" "$OUT" >/dev/null
echo "rootfs version: $VERSION"
echo "node: v$NODE_VERSION"
