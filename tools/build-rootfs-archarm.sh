#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Build an Arch Linux ARM aarch64 rootfs with the current Node official Linux/arm64 build embedded
# at /opt/node-runtime and exposed at /usr/local/bin/{node,npm,npx}. No root or chroot is needed: the host pacman
# updates the target's package database, with user/mount namespaces hiding the host's ALPM hooks.
# A glibc aarch64 cross compiler is required for the guest statx mount-id shim; set MNTID_CC when it is not
# on PATH (the CI installs gcc-aarch64-linux-gnu and libc6-dev-arm64-cross). A host pacman (the CI installs
# pacman-package-manager) and
# HOST_CC (default cc, x86_64 hosts only) are needed to remove boot-only packages from the image before packing.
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
PACMAN="${PACMAN:-pacman}"
command -v "$PACMAN" >/dev/null 2>&1 || {
  echo "rootfs: host pacman not found: $PACMAN" >&2
  echo "rootfs: install pacman-package-manager or set PACMAN" >&2
  exit 2
}
HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
  x86_64|aarch64) ;;
  *) echo "rootfs: unsupported host architecture: $HOST_ARCH" >&2; exit 2 ;;
esac
# libalpm refuses to run as an unprivileged user even with --root. Enter a user namespace (or stay in the
# current root) and remove the host's ALPM hook directories from the mount namespace. The host pacman is
# used only as an offline editor of the target's local database; package scriptlets are disabled and the
# target's hooks are moved aside for the transaction. Without this, a host mkinitcpio hook would try to
# execute the target's aarch64 tools on the x86 build host.
run_pacman() {
  local -a ns
  if [ "$(id -u)" -eq 0 ]; then
    ns=(unshare -m)
  else
    unshare -Ur true 2>/dev/null || {
      echo "rootfs: host pacman needs root or unprivileged user namespaces" >&2
      exit 2
    }
    ns=(unshare -Ur -m)
  fi
  "${ns[@]}" bash -c '
    set -eu
    empty=$1
    shift
    if [ -d /usr/share/libalpm/hooks ]; then
      mount --bind "$empty" /usr/share/libalpm/hooks
    fi
    if [ -d /etc/pacman.d/hooks ]; then
      mount --bind "$empty" /etc/pacman.d/hooks
    fi
    exec "$@"
  ' bash "$EMPTY_HOOKS" "$PACMAN" "$@"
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

# The container never boots a kernel. Remove the boot-only packages from pacman's database instead of
# pinning them with IgnorePkg: keeping a partial set pinned makes every later pacman -Syu an unsupported
# partial upgrade and is what breaks once a repository package needs a newer glibc. After this step every
# remaining package can move together; whole-rootfs replacement remains the base-update unit.
#
# The host pacman operates on <rootfs>/var/lib/pacman, not on a running guest. libalpm insists on euid 0
# and runs <rootfs>/usr/bin/ldconfig under a chroot; neither the x86 build host nor an unprivileged CI
# user can execute the aarch64 loader. A private mount namespace hides the host's hooks, and when the
# host architecture differs a tiny host-architecture no-op ldconfig is swapped in for the transaction
# only. Package scriptlets are disabled and the target's hooks are moved aside, so no guest binary runs.
EMPTY_HOOKS="$WORK/pacman-empty-hooks"
REMOVE_CFG="$WORK/pacman-remove.conf"
HOOKS_SAVED="$WORK/rootfs-hooks-saved"
LDCONFIG_SAVED="$WORK/rootfs-ldconfig-saved"
LDCONFIG_STUB="$WORK/ldconfig-stub"
PACMAN_ARGS=(--config "$REMOVE_CFG" --root "$ROOTFS" --dbpath "$ROOTFS/var/lib/pacman")
mkdir -p "$EMPTY_HOOKS"
printf '[options]\nArchitecture = aarch64\nSigLevel = Never\n' > "$REMOVE_CFG"

BOOT_PKGS_PATTERN='^linux-aarch64$|^linux-firmware($|-)|^mkinitcpio($|-)'
mapfile -t BOOT_PKGS < <("$PACMAN" "${PACMAN_ARGS[@]}" -Qq |
  grep -E "$BOOT_PKGS_PATTERN" || true)
printf '%s\n' "${BOOT_PKGS[@]}" | grep -qx 'linux-aarch64' || {
  echo "rootfs: boot package linux-aarch64 is not installed; refusing an incomplete package database" >&2
  exit 1
}

cleanup_rootfs_pacman() {
  if [ -d "$HOOKS_SAVED" ]; then
    rm -rf "$ROOTFS/usr/share/libalpm/hooks"
    mkdir -p "$ROOTFS/usr/share/libalpm"
    mv "$HOOKS_SAVED" "$ROOTFS/usr/share/libalpm/hooks"
  fi
  if [ -d "$LDCONFIG_SAVED" ]; then
    for path in usr/bin/ldconfig usr/sbin/ldconfig; do
      if [ -e "$LDCONFIG_SAVED/$path" ]; then
        mkdir -p "$(dirname "$ROOTFS/$path")"
        rm -f "$ROOTFS/$path"
        cp -a "$LDCONFIG_SAVED/$path" "$ROOTFS/$path"
      fi
    done
    rm -rf "$LDCONFIG_SAVED"
  fi
}
trap cleanup_rootfs_pacman EXIT
rm -rf "$HOOKS_SAVED" "$LDCONFIG_SAVED" "$LDCONFIG_STUB" "$WORK/ldconfig-stub.S"

# The mkinitcpio hooks are deleted permanently; all other hooks are restored after the transaction.
rm -f "$ROOTFS"/usr/share/libalpm/hooks/*mkinitcpio* 2>/dev/null || true
if [ -d "$ROOTFS/usr/share/libalpm/hooks" ]; then
  mv "$ROOTFS/usr/share/libalpm/hooks" "$HOOKS_SAVED"
fi

if [ "$HOST_ARCH" = x86_64 ]; then
  HOST_CC="${HOST_CC:-cc}"
  command -v "$HOST_CC" >/dev/null 2>&1 || {
    echo "rootfs: host C compiler not found: $HOST_CC (needed for the ldconfig no-op on x86_64)" >&2
    exit 2
  }
  [ -e "$ROOTFS/usr/bin/ldconfig" ] || {
    echo "rootfs: target has no usr/bin/ldconfig; host pacman would fail in its ldconfig step" >&2
    exit 1
  }
  cat > "$WORK/ldconfig-stub.S" <<'EOF'
.text
.globl _start
.type _start, @function
_start:
  mov $60, %rax
  xor %rdi, %rdi
  syscall
EOF
  "$HOST_CC" -nostdlib -static -no-pie -Wl,-e,_start -o "$LDCONFIG_STUB" "$WORK/ldconfig-stub.S"
  # Save every original before replacing any. Some filesystems expose usr/bin/ldconfig and
  # usr/sbin/ldconfig as the same inode; replacing the first path would otherwise poison the
  # saved copy of the second.
  for path in usr/bin/ldconfig usr/sbin/ldconfig; do
    if [ -e "$ROOTFS/$path" ]; then
      mkdir -p "$LDCONFIG_SAVED/$(dirname "$path")"
      cp -a "$ROOTFS/$path" "$LDCONFIG_SAVED/$path"
    fi
  done
  for path in usr/bin/ldconfig usr/sbin/ldconfig; do
    if [ -e "$LDCONFIG_SAVED/$path" ]; then
      mkdir -p "$(dirname "$ROOTFS/$path")"
      rm -f "$ROOTFS/$path"
      cp "$LDCONFIG_STUB" "$ROOTFS/$path"
      chmod 0755 "$ROOTFS/$path"
    fi
  done
fi

run_pacman "${PACMAN_ARGS[@]}" -R --noconfirm --noscriptlet "${BOOT_PKGS[@]}"

remaining="$("$PACMAN" "${PACMAN_ARGS[@]}" -Qq |
  grep -E "$BOOT_PKGS_PATTERN" || true)"
[ -z "$remaining" ] || {
  echo "rootfs: boot-only packages remain after removal: $remaining" >&2
  exit 1
}
cleanup_rootfs_pacman
trap - EXIT
rm -f "$LDCONFIG_STUB" "$WORK/ldconfig-stub.S"

# Trim only things a container does not use at runtime. Keep /usr/include and all shared libraries so the
# base can still install development tooling and survive rolling updates. The boot-only packages are gone
# from the package database; glibc and systemd follow current updates.
rm -rf \
  "$ROOTFS/boot" "$ROOTFS/usr/lib/modules" "$ROOTFS/usr/lib/firmware" \
  "$ROOTFS/usr/share/doc" "$ROOTFS/usr/share/man" "$ROOTFS/usr/share/info" \
  "$ROOTFS/usr/share/locale" "$ROOTFS/usr/share/i18n" "$ROOTFS/usr/share/vim" \
  "$ROOTFS/usr/share/gir-1.0" "$ROOTFS/usr/lib/udev" \
  "$ROOTFS/usr/lib/security" "$ROOTFS/usr/lib/xtables" "$ROOTFS/usr/share/hwdata"
# Defensive: the mkinitcpio package is gone, so no later package transaction should restore its hooks. Delete any
# residue left by an upstream packaging change; otherwise an initcpio-data update could try to build an initramfs
# with the trimmed /boot and modules.
rm -f "$ROOTFS"/usr/share/libalpm/hooks/*mkinitcpio*
rm -rf "$ROOTFS/var/cache/pacman/pkg"/* 2>/dev/null || true
find "$ROOTFS/usr/lib" -name '*.a' -delete 2>/dev/null || true

# glibc is the one package whose ABI and kernel floor can invalidate a whole rootfs update. Record what this build
# actually contains, and compare it with the last accepted value. This is deliberately a warning, not a gate: a device
# whose kernel is below glibc's floor cannot be repaired by another rootfs update, and users asked to keep normal
# full-upgrade behavior while being told that support is no longer guaranteed.
GLIBC_DESC="$(find "$ROOTFS/var/lib/pacman/local" -path '*/glibc-*/desc' -type f 2>/dev/null | head -1)"
[ -n "$GLIBC_DESC" ] || { echo "rootfs: glibc package is missing from the target database" >&2; exit 1; }
GLIBC_VERSION="$(awk '/^%VERSION%$/{getline; print; exit}' "$GLIBC_DESC")"
[ -n "$GLIBC_VERSION" ] || { echo "rootfs: could not read the target glibc version" >&2; exit 1; }
GLIBC_BASELINE="$ROOT/tools/rootfs-archarm-glibc.json"
[ -f "$GLIBC_BASELINE" ] || { echo "rootfs: missing glibc baseline: $GLIBC_BASELINE" >&2; exit 1; }
GLIBC_UPSTREAM="${GLIBC_VERSION%%+*}"
GLIBC_UPSTREAM="${GLIBC_UPSTREAM%%-*}"
GLIBC_BASELINE_VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["glibc"])' "$GLIBC_BASELINE")"
GLIBC_CHANGED=false
if [ "$GLIBC_VERSION" != "$GLIBC_BASELINE_VERSION" ]; then
  GLIBC_CHANGED=true
  echo "rootfs: glibc changed since the accepted baseline: $GLIBC_BASELINE_VERSION -> $GLIBC_VERSION" >&2
  echo "rootfs: review minKernel/proot compatibility, then update tools/rootfs-archarm-glibc.json" >&2
else
  echo "rootfs: glibc $GLIBC_VERSION (matches the accepted baseline)"
fi
mkdir -p "$ROOTFS/etc/messagent"
python3 - "$ROOTFS" "$VERSION" "$GLIBC_VERSION" "$GLIBC_UPSTREAM" "$GLIBC_BASELINE" "$GLIBC_CHANGED" <<'PYMETA'
import json, os, sys
rootfs, version, glibc, upstream, baseline_path, changed = sys.argv[1:]
baseline = json.load(open(baseline_path, encoding="utf-8"))
metadata = {
    "id": "archarm",
    "version": version,
    "distro": "archarm",
    "packageManager": "pacman",
    "glibcVersion": glibc,
    "glibcUpstream": upstream,
    "minKernel": baseline["minKernel"],
    "testedKernel": baseline["testedKernel"],
    "glibcChanged": changed == "true",
}
os.makedirs(os.path.join(rootfs, "etc", "messagent"), exist_ok=True)
with open(os.path.join(rootfs, "etc", "messagent", "rootfs.json"), "w", encoding="utf-8") as f:
    json.dump(metadata, f, indent=2)
    f.write("\n")
PYMETA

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

# Roll through the container safely: stop updates from re-extracting trimmed docs/locales/kernel files.
# The boot-only packages are already removed from the package database; no IgnorePkg hold is needed, so a
# later pacman -Syu can move every installed package (including glibc and systemd) as one transaction.
# DisableSandbox and CheckSpace are proot compatibility settings (pacman has no Landlock and cannot resolve
# cachedir mount points under proot's /proc). HoldPkg already defaults to "pacman glibc" upstream and is left
# untouched; mirrorlist is also left as the distribution ships it.
python3 - "$ROOTFS/etc/pacman.conf" <<'PACMANCFG'
import sys
path = sys.argv[1]
lines = open(path, encoding='utf-8').read().splitlines()
drop = ("IgnorePkg", "NoExtract", "DisableSandbox", "CheckSpace", "#CheckSpace")
insert = [
    "DisableSandbox",
    "#CheckSpace   # proot cannot resolve cachedir mount points from /proc",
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
