#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Build an Arch Linux ARM aarch64 rootfs with the current Node official Linux/arm64 build embedded
# at /opt/node-runtime and exposed at /usr/local/bin/{node,npm,npx}. No root/chroot/pacman is needed.
# A glibc aarch64 cross compiler is required for the guest statx mount-id shim; set MNTID_CC when it is not
# on PATH (the CI installs gcc-aarch64-linux-gnu).
#
#   usage: tools/build-rootfs-archarm.sh --version <ver> [--node-version <ver>] [--out DIR] [--work DIR]
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION=""
NODE_VERSION=""
OUT="$ROOT/dist/rootfs"
WORK="${WORK:-$ROOT/.cache/rootfs}"
ALARM_URL="${ALARM_TARBALL_URL:-http://os.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz}"
# The redirector serves plain HTTP and its certificate does not match os.archlinuxarm.org. Authenticate the payload with
# the distribution's detached PGP signature instead; the full fingerprint is pinned here rather than trusted from the
# download's own directory.
ALARM_FPR="68B3537F39A313B3E574D06777193F152BDBE6A6"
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
MNTID_CC="${MNTID_CC:-aarch64-linux-gnu-gcc}"
command -v "$MNTID_CC" >/dev/null 2>&1 || {
  echo "rootfs: aarch64 glibc cross compiler not found: $MNTID_CC" >&2
  echo "rootfs: install gcc-aarch64-linux-gnu or set MNTID_CC" >&2
  exit 2
}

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
ALARM_SIG="$ALARM_TGZ.sig"
ALARM_KEY="$WORK/archlinuxarm-signing-key.asc"
GNUPGHOME="$WORK/gnupg"
export GNUPGHOME
rm -rf "$GNUPGHOME"
mkdir -m 700 "$GNUPGHOME"
curl -fsSL --retry 3 --max-time 30 \
  "https://keyserver.ubuntu.com/pks/lookup?op=get&options=mr&search=0x${ALARM_FPR}" -o "$ALARM_KEY"
gpg --batch --quiet --import "$ALARM_KEY"
IMPORTED_FPR="$(gpg --batch --with-colons --import-options show-only --import "$ALARM_KEY" |
  awk -F: '$1 == "fpr" { print $10; exit }')"
[ "$IMPORTED_FPR" = "$ALARM_FPR" ] || { echo "signing key fingerprint mismatch: $IMPORTED_FPR" >&2; exit 1; }

verify_alarm() {
  local status="$WORK/alarm-gpg.status"
  gpg --batch --status-fd 1 --verify "$ALARM_SIG" "$ALARM_TGZ" >"$status" 2>/dev/null || return 1
  grep -q "^\[GNUPG:\] VALIDSIG .* ${ALARM_FPR}\$" "$status"
}

if [ -s "$ALARM_TGZ" ] && { [ ! -s "$ALARM_SIG" ] || ! verify_alarm; }; then
  # A cached tarball may predate the latest signature. Drop the pair and fetch both again instead of failing a rebuild.
  rm -f "$ALARM_TGZ" "$ALARM_SIG"
fi
[ -s "$ALARM_TGZ" ] || curl -fL --retry 3 --retry-delay 5 -o "$ALARM_TGZ" "$ALARM_URL"
[ -s "$ALARM_SIG" ] || curl -fL --retry 3 --retry-delay 5 -o "$ALARM_SIG" "${ALARM_URL}.sig"
verify_alarm || { echo "Arch Linux ARM signature verification failed" >&2; exit 1; }

NODE_TGZ="$WORK/node-v${NODE_VERSION}-linux-arm64.tar.gz"
if [ ! -s "$NODE_TGZ" ]; then
  curl -fL --retry 3 -o "$NODE_TGZ" "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-arm64.tar.gz"
fi
echo "$NODE_SHA  $NODE_TGZ" | sha256sum -c -

ROOTFS="$WORK/rootfs"
# A previous build leaves directories exactly as the upstream tar stored them, including read-only
# ca-certificates directories. Make the tree writable before replacing it; otherwise a second build
# fails in `rm -rf` instead of rebuilding.
if [ -d "$ROOTFS" ]; then
  chmod -R u+rwX "$ROOTFS" 2>/dev/null || true
fi
rm -rf "$ROOTFS" "$WORK/node"
mkdir -p "$ROOTFS" "$WORK/node"
# --delay-directory-restore keeps read-only directories (e.g. ca-certificates/extracted) from blocking later files.
tar xzf "$ALARM_TGZ" -C "$ROOTFS" --delay-directory-restore
tar xzf "$NODE_TGZ" -C "$WORK/node"
NODE_DIR="$(find "$WORK/node" -maxdepth 1 -mindepth 1 -type d -name 'node-v*-linux-arm64' | head -1)"
[ -n "$NODE_DIR" ] || { echo "Node archive has no node-v*-linux-arm64 directory" >&2; exit 1; }

# Trim only things a container does not use at runtime. Keep /usr/include and all shared libraries so the
# base can still install development tooling and survive rolling updates. The Linux kernel/firmware remain pinned
# below because the container never boots them; glibc and systemd follow current updates.
rm -rf \
  "$ROOTFS/boot" "$ROOTFS/usr/lib/modules" "$ROOTFS/usr/lib/firmware" \
  "$ROOTFS/usr/share/doc" "$ROOTFS/usr/share/man" "$ROOTFS/usr/share/info" \
  "$ROOTFS/usr/share/locale" "$ROOTFS/usr/share/i18n" "$ROOTFS/usr/share/vim" \
  "$ROOTFS/usr/share/gir-1.0" "$ROOTFS/usr/lib/udev" \
  "$ROOTFS/usr/lib/security" "$ROOTFS/usr/lib/xtables" "$ROOTFS/usr/share/hwdata"
# The container never boots its installed kernel. Remove mkinitcpio's ALPM hooks so an unrelated update (systemd,
# initcpio data, cryptsetup) cannot trigger an initramfs build with the trimmed /boot and modules. The mkinitcpio
# package is also pinned below so a package upgrade cannot restore these hooks.
rm -f "$ROOTFS"/usr/share/libalpm/hooks/*mkinitcpio*
rm -rf "$ROOTFS/var/cache/pacman/pkg"/* 2>/dev/null || true
find "$ROOTFS/usr/lib" -name '*.a' -delete 2>/dev/null || true

mkdir -p "$ROOTFS/opt/node-runtime" "$ROOTFS/opt/node" "$ROOTFS/usr/local/bin" \
         "$ROOTFS/root" "$ROOTFS/tmp" "$ROOTFS/dev/shm" "$ROOTFS/var/cache/pacman/pkg" "$ROOTFS/var/lib/pacman"
cp -a "$NODE_DIR"/. "$ROOTFS/opt/node-runtime/"
rm -f "$ROOTFS/usr/local/bin/node" "$ROOTFS/usr/local/bin/npm" "$ROOTFS/usr/local/bin/npx" "$ROOTFS/usr/local/bin/corepack"
ln -s /opt/node-runtime/bin/node "$ROOTFS/usr/local/bin/node"
ln -s /opt/node-runtime/bin/npm "$ROOTFS/usr/local/bin/npm"
ln -s /opt/node-runtime/bin/npx "$ROOTFS/usr/local/bin/npx"
if [ -x "$ROOTFS/opt/node-runtime/bin/corepack" ]; then
  ln -s /opt/node-runtime/bin/corepack "$ROOTFS/usr/local/bin/corepack"
fi

# systemd 256+ chases paths with statx() mount ids. Android kernels before 5.8 do not provide that field,
# and proot has no name_to_handle_at fallback, so sysusers/tmpfiles fail with EUNATCH on those devices.
# The guest shim fills the requested mount id from the filesystem device number; it is a no-op where the
# kernel already supplies one. It is intentionally a rootfs file rather than a daemon/host change because
# both the proot and chroot backends need it.
MNTID_SRC="$ROOT/tools/messagent-mntid.c"
MNTID_SO="$ROOTFS/usr/lib/libmessagent-mntid.so"
"$MNTID_CC" -shared -fPIC -O2 -Wall -Wextra -Werror -o "$MNTID_SO" "$MNTID_SRC"
printf '/usr/lib/libmessagent-mntid.so\n' > "$ROOTFS/etc/ld.so.preload"

# Roll through the container safely: keep the kernel/firmware pinned and stop updates from re-extracting trimmed
# docs/locales/firmware/kernel files. DisableSandbox and CheckSpace are proot compatibility settings (pacman has no
# Landlock and cannot resolve cachedir mount points under proot's /proc). HoldPkg already defaults to "pacman glibc"
# upstream and is left untouched; mirrorlist is also left as the distribution ships it.
python3 - "$ROOTFS/etc/pacman.conf" <<'PACMANCFG'
import sys
path = sys.argv[1]
lines = open(path, encoding='utf-8').read().splitlines()
drop = ("IgnorePkg", "NoExtract", "DisableSandbox", "CheckSpace", "#CheckSpace")
insert = [
    "DisableSandbox",
    "#CheckSpace   # proot cannot resolve cachedir mount points from /proc",
    "IgnorePkg = linux-aarch64 linux-api-headers linux-firmware* mkinitcpio",
    "NoExtract = usr/share/man/* usr/share/doc/* usr/share/locale/* usr/share/info/* usr/share/i18n/* usr/lib/firmware/* usr/lib/modules/* boot/*",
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
