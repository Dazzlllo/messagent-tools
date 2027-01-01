#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Build a Debian stable aarch64 rootfs with the current Node official Linux/arm64 build embedded
# at /opt/node-runtime and exposed at /usr/local/bin/{node,npm,npx}. debootstrap runs the target's
# maintainer scripts through qemu-user (binfmt), so this builder needs root and an enabled
# qemu-aarch64 handler. A host aarch64 glibc cross compiler is required for the guest statx
# mount-id shim; set MNTID_CC when it is not on PATH.
#
#   usage: tools/build-rootfs-debian.sh --version <ver> --suite <codename> [--node-version <ver>] [--out DIR] [--work DIR]
set -euo pipefail
SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# debootstrap's second stage needs a chroot and the target's package scripts need a real root.
# Elevate once here so a local run and a CI run take the same path.
if [ "$(id -u)" -ne 0 ]; then
  if command -v sudo >/dev/null 2>&1; then
    exec sudo -E -- bash "$SCRIPT" "$@"
  fi
  echo "rootfs: needs root for debootstrap's chroot; rerun as root" >&2
  exit 2
fi

VERSION=""
SUITE=""
NODE_VERSION=""
OUT="$ROOT/dist/rootfs"
WORK="${WORK:-$ROOT/.cache/rootfs-debian}"
MIRROR="${DEBIAN_MIRROR:-http://deb.debian.org/debian}"
SECURITY_MIRROR="${DEBIAN_SECURITY_MIRROR:-http://deb.debian.org/debian-security}"
MNTID_CC="${MNTID_CC:-aarch64-linux-gnu-gcc}"
QEMU="${QEMU_AARCH64:-/usr/bin/qemu-aarch64-static}"
while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION="${2:?}"; shift 2 ;;
    --suite) SUITE="${2:?}"; shift 2 ;;
    --node-version) NODE_VERSION="${2:?}"; shift 2 ;;
    --out) OUT="${2:?}"; shift 2 ;;
    --work) WORK="${2:?}"; shift 2 ;;
    -h|--help) sed -n '2,9p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "usage: $0 --version <ver> --suite <codename> [--node-version <ver>] [--out DIR] [--work DIR]" >&2; exit 2 ;;
  esac
done
[ -n "$VERSION" ] || { echo "--version is required" >&2; exit 2; }
[ -n "$SUITE" ] || { echo "--suite is required (a Debian codename such as trixie)" >&2; exit 2; }
case "$VERSION" in */*|*' '*) echo "invalid version: $VERSION" >&2; exit 2 ;; esac
case "$SUITE" in
  stable|oldstable|testing|unstable)
    echo "rootfs: --suite must be a Debian codename (for example trixie), not $SUITE" >&2
    exit 2 ;;
  */*|*' '*) echo "invalid suite: $SUITE" >&2; exit 2 ;;
esac
for tool in debootstrap python3 curl sha256sum tar unshare chroot mount; do
  command -v "$tool" >/dev/null 2>&1 || { echo "rootfs: missing host tool: $tool" >&2; exit 2; }
done
[ -x "$QEMU" ] || { echo "rootfs: qemu-aarch64-static not found at $QEMU (set QEMU_AARCH64)" >&2; exit 2; }
command -v "$MNTID_CC" >/dev/null 2>&1 || {
  echo "rootfs: aarch64 glibc cross compiler not found: $MNTID_CC" >&2
  echo "rootfs: install gcc-aarch64-linux-gnu or set MNTID_CC" >&2
  exit 2
}
if [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
  echo "rootfs: qemu-aarch64 binfmt handler is not registered" >&2
  echo "rootfs: install qemu-user-static and run 'update-binfmts --enable qemu-aarch64'" >&2
  exit 2
fi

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
echo "rootfs: Debian $SUITE + Node v${NODE_VERSION}"

NODE_TGZ="$WORK/node-v${NODE_VERSION}-linux-arm64.tar.gz"
if [ ! -s "$NODE_TGZ" ]; then
  curl -fL --retry 3 -o "$NODE_TGZ" "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-arm64.tar.gz"
fi
echo "$NODE_SHA  $NODE_TGZ" | sha256sum -c -

ROOTFS="$WORK/rootfs"
if [ -d "$ROOTFS" ]; then
  chmod -R u+rwX "$ROOTFS" 2>/dev/null || true
fi
rm -rf "$ROOTFS" "$WORK/node"
mkdir -p "$ROOTFS" "$WORK/node"

# First stage only downloads and unpacks the base system. The second stage runs maintainer scripts inside the
# target, which is why it needs the qemu handler.
debootstrap --arch=arm64 --foreign --variant=minbase --components=main \
  --include=ca-certificates,libstdc++6,libatomic1 \
  "$SUITE" "$ROOTFS" "$MIRROR"
cp "$QEMU" "$ROOTFS/usr/bin/qemu-aarch64-static"
chmod 0755 "$ROOTFS/usr/bin/qemu-aarch64-static"
mkdir -p "$ROOTFS/proc" "$ROOTFS/sys" "$ROOTFS/dev"
# The interpreter is only needed while the maintainer scripts run; keep it out of the finished image.
trap 'rm -f "$ROOTFS/usr/bin/qemu-aarch64-static"' EXIT

SECOND_LOG="$WORK/debootstrap-second.log"
# /proc, /sys and /dev are mounted in a private namespace so they cannot leak into the build host when the
# command fails. Some maintainer scripts use them.
unshare -m --propagation private bash -c '
  set -euo pipefail
  rootfs=$1
  mount -t proc proc "$rootfs/proc"
  mount --bind /sys "$rootfs/sys"
  mount --bind /dev "$rootfs/dev"
  chroot "$rootfs" /debootstrap/debootstrap --second-stage
' bash "$ROOTFS" 2>&1 | tee "$SECOND_LOG"
rm -rf "$ROOTFS/debootstrap" "$ROOTFS/usr/bin/qemu-aarch64-static"

# sources.list is rewritten below, so the image does not depend on which entries debootstrap guessed.
mkdir -p "$ROOTFS/etc/apt/apt.conf.d" "$ROOTFS/etc/apt/sources.list.d" "$ROOTFS/etc/dpkg/dpkg.cfg.d"
cat > "$ROOTFS/etc/apt/sources.list" <<EOF
deb $MIRROR $SUITE main
deb $MIRROR $SUITE-updates main
deb $SECURITY_MIRROR $SUITE-security main
EOF
rm -f "$ROOTFS"/etc/apt/sources.list.d/*

# proot has no real privilege changes: apt's _apt sandbox user would still be the app uid and cannot chown the
# archive cache. Run apt as the guest root (the chroot backend is already root). Translations are never needed.
cat > "$ROOTFS/etc/apt/apt.conf.d/99messagent" <<'EOF'
APT::Sandbox::User "root";
Acquire::Languages "none";
EOF

# Keep future package transactions from restoring the docs/man/locale tree trimmed below, while the Debian
# copyright notice every package installs under /usr/share/doc stays present.
cat > "$ROOTFS/etc/dpkg/dpkg.cfg.d/99messagent" <<'EOF'
path-exclude=/usr/share/doc/*
path-include=/usr/share/doc/*/copyright
path-exclude=/usr/share/man/*
path-exclude=/usr/share/info/*
path-exclude=/usr/share/locale/*
EOF

# No boot kernel or firmware belongs in a container rootfs.
rm -rf "$ROOTFS"/boot/* "$ROOTFS/usr/lib/modules" "$ROOTFS/usr/lib/firmware"
# Keep each package's copyright file; everything else under /usr/share/doc is documentation. Remove deeper content
# first so the remaining package-level entries can be deleted without -exec placeholders being parsed by the outer find.
if [ -d "$ROOTFS/usr/share/doc" ]; then
  find "$ROOTFS/usr/share/doc" -mindepth 3 -delete
  find "$ROOTFS/usr/share/doc" -mindepth 2 -maxdepth 2 ! -name copyright -delete
fi
rm -rf "$ROOTFS/usr/share/man" "$ROOTFS/usr/share/info" "$ROOTFS/usr/share/locale" \
  "$ROOTFS/usr/share/i18n" "$ROOTFS/usr/share/gir-1.0" "$ROOTFS/var/cache/apt/archives"/*.deb \
  "$ROOTFS/var/lib/apt/lists"/* "$ROOTFS/var/log/apt" "$ROOTFS/var/log/dpkg.log" \
  "$ROOTFS/var/log/alternatives.log" "$ROOTFS/var/log/bootstrap.log" "$ROOTFS/var/log/faillog" \
  "$ROOTFS/var/log/lastlog" "$ROOTFS/var/log/wtmp" "$ROOTFS/var/log/btmp"
mkdir -p "$ROOTFS/var/cache/apt/archives/partial" "$ROOTFS/var/lib/apt/lists/partial"

# proot/chroot has no netd; use a static resolver inside the guest. debootstrap copied the builder's hostname and
# /etc/hosts; replace them so the image does not carry the CI host identity.
rm -f "$ROOTFS/etc/resolv.conf"
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$ROOTFS/etc/resolv.conf"
printf 'debian\n' > "$ROOTFS/etc/hostname"
cat > "$ROOTFS/etc/hosts" <<'EOF'
127.0.0.1 localhost
::1 localhost ip6-localhost ip6-loopback
EOF
rm -f "$ROOTFS/etc/machine-id"

# debootstrap creates static device nodes for its chroot. The app's proot and privileged launchers provide their own
# /dev, so the image ships an empty one and the tar stays free of device entries the app cannot create.
rm -rf "$ROOTFS/dev"/*
mkdir -p "$ROOTFS/dev/shm" "$ROOTFS/dev/pts"

mkdir -p "$ROOTFS/opt/node-runtime" "$ROOTFS/usr/local/bin" "$ROOTFS/root" "$ROOTFS/tmp"
tar xzf "$NODE_TGZ" -C "$WORK/node"
NODE_DIR="$(find "$WORK/node" -maxdepth 1 -mindepth 1 -type d -name 'node-v*-linux-arm64' | head -1)"
[ -n "$NODE_DIR" ] || { echo "Node archive has no node-v*-linux-arm64 directory" >&2; exit 1; }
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
# kernel already supplies one. Both the proot and chroot backends need it.
MNTID_SRC="$ROOT/tools/messagent-mntid.c"
MNTID_SO="$ROOTFS/usr/lib/libmessagent-mntid.so"
"$MNTID_CC" -shared -fPIC -O2 -Wall -Wextra -Werror -o "$MNTID_SO" "$MNTID_SRC"
printf '/usr/lib/libmessagent-mntid.so\n' > "$ROOTFS/etc/ld.so.preload"

# glibc is the one package whose ABI and kernel floor can invalidate a whole rootfs update. Record what this build
# actually contains. Debian stable keeps the same glibc upstream version across point releases, so the baseline
# compares that upstream version, not the +deb13uN suffix. This is deliberately a warning, not a gate.
GLIBC_VERSION="$(python3 - "$ROOTFS/var/lib/dpkg/status" <<'PY'
import re, sys
text = open(sys.argv[1], encoding='utf-8').read()
for block in re.split(r'\n\n+', text):
    if re.search(r'^Package: libc6$', block, re.M):
        m = re.search(r'^Version: (.+)$', block, re.M)
        if m:
            print(m.group(1).strip())
            raise SystemExit(0)
raise SystemExit('rootfs: libc6 is missing from the dpkg status database')
PY
)"
[ -n "$GLIBC_VERSION" ] || { echo "rootfs: could not read the target glibc version" >&2; exit 1; }
GLIBC_UPSTREAM="$(python3 - "$GLIBC_VERSION" <<'PY'
import re, sys
m = re.match(r'([0-9]+(?:\.[0-9]+)*)', sys.argv[1])
if not m:
    raise SystemExit('could not parse the glibc version: ' + sys.argv[1])
print(m.group(1))
PY
)"
DISTRO_VERSION="$(python3 - "$ROOTFS/etc/os-release" <<'PY'
import sys
values = {}
for line in open(sys.argv[1], encoding='utf-8'):
    if '=' in line:
        k, v = line.rstrip('\n').split('=', 1)
        values[k] = v.strip().strip('"')
print(values.get('VERSION_ID', ''))
PY
)"
GLIBC_BASELINE="$ROOT/tools/rootfs-debian-glibc.json"
[ -f "$GLIBC_BASELINE" ] || { echo "rootfs: missing glibc baseline: $GLIBC_BASELINE" >&2; exit 1; }
read -r GLIBC_BASELINE_UPSTREAM BASELINE_SUITE < <(python3 - "$GLIBC_BASELINE" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding='utf-8'))
print(data['glibcUpstream'], data.get('suite', ''))
PY
)
GLIBC_CHANGED=false
if [ "$GLIBC_UPSTREAM" != "$GLIBC_BASELINE_UPSTREAM" ]; then
  GLIBC_CHANGED=true
  echo "rootfs: glibc changed since the accepted baseline: $GLIBC_BASELINE_UPSTREAM -> $GLIBC_UPSTREAM" >&2
  echo "rootfs: review minKernel/proot compatibility, then update tools/rootfs-debian-glibc.json" >&2
else
  echo "rootfs: glibc $GLIBC_VERSION (upstream $GLIBC_UPSTREAM matches the accepted baseline)"
fi
if [ -n "$BASELINE_SUITE" ] && [ "$SUITE" != "$BASELINE_SUITE" ]; then
  echo "rootfs: suite changed since the accepted baseline: $BASELINE_SUITE -> $SUITE" >&2
  echo "rootfs: review the new release, then update tools/rootfs-debian-glibc.json" >&2
fi
mkdir -p "$ROOTFS/etc/messagent"
python3 - "$ROOTFS" "$VERSION" "$SUITE" "$DISTRO_VERSION" "$GLIBC_VERSION" "$GLIBC_UPSTREAM" "$GLIBC_BASELINE" "$GLIBC_CHANGED" <<'PYMETA'
import json, os, sys
rootfs, version, suite, distro_version, glibc, upstream, baseline_path, changed = sys.argv[1:]
baseline = json.load(open(baseline_path, encoding="utf-8"))
metadata = {
    "id": "debian",
    "version": version,
    "distro": "debian",
    "distroVersion": distro_version,
    "suite": suite,
    "packageManager": "apt",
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

chmod -R a+rX "$ROOTFS"
find "$ROOTFS" -type f -perm /6000 -exec chmod ug-s {} + 2>/dev/null || true
bash "$ROOT/tools/pack-rootfs.sh" "$ROOTFS" debian "$VERSION" "$OUT" >/dev/null
echo "rootfs version: $VERSION"
echo "node: v$NODE_VERSION"
echo "glibc: $GLIBC_VERSION"
echo "suite: $SUITE"
