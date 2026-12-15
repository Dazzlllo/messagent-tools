#!/system/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
#
# Runs as root, **inside** the root filesystem's future root: it prepares what a distribution needs and then chroots.
#
# # Mounts are opt-in, and that is a measured decision
#
# A distribution likes `/proc`, `/dev` and `/sys` bound in. On this class of ROM that is not free: `unshare -m` gives a
# new mount namespace, but its mount table is still **shared**, so a `mount` inside it propagates to the host. The
# standard fix (`mount --make-rprivate /`) does not exist in toybox — measured: exit code 1, "bad /etc/fstab" — and the
# result is worse than missing pseudo-filesystems: the bind stays in the *global* table after the sandbox exits, so the
# next rootfs install walks into a read-only `/sys` owned by root and fails with `permission denied`.
#
# So: default = no mounts (measured enough for `node`/`npm`: both run fine, `/proc` is simply empty). `SB_SANDBOX_MOUNTS=1`
# turns them on, and then the trap below guarantees they are removed when this process ends, because the process that
# made them is the process that cleans them up.
set -eu

: "${SB_ROOTFS:?root-inner needs SB_ROOTFS}"
: "${SB_BUNDLE:?root-inner needs SB_BUNDLE}"

BIN=/system/bin
BUNDLE_MOUNT="${SB_ROOTFS}/.messagent/bundle"
mounts=0

mkdir -p "${BUNDLE_MOUNT}"

if [ "${SB_SANDBOX_MOUNTS:-0}" = "1" ]; then
  mounts=1
  mkdir -p "${SB_ROOTFS}/proc" "${SB_ROOTFS}/dev" "${SB_ROOTFS}/sys"
  "${BIN}/mount" -t proc proc "${SB_ROOTFS}/proc" 2>/dev/null || true
  "${BIN}/mount" --bind /dev "${SB_ROOTFS}/dev" 2>/dev/null || true
  "${BIN}/mount" --bind /sys "${SB_ROOTFS}/sys" 2>/dev/null || true
fi

# The bundle bind is not optional: the MCP server itself lives in app storage, outside the new root. It is unmounted on
# every exit path below.
cleanup() {
  "${BIN}/umount" "${BUNDLE_MOUNT}" 2>/dev/null || true
  if [ "${mounts}" = "1" ]; then
    "${BIN}/umount" "${SB_ROOTFS}/sys" 2>/dev/null || true
    "${BIN}/umount" "${SB_ROOTFS}/dev" 2>/dev/null || true
    "${BIN}/umount" "${SB_ROOTFS}/proc" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

if ! "${BIN}/mount" --bind "${SB_BUNDLE}" "${BUNDLE_MOUNT}"; then
  echo "root-inner: could not bind the bundle into ${BUNDLE_MOUNT}" >&2
  exit 1
fi

# The guest's own PATH, not Android's: inside the rootfs `/system/bin` does not exist, and the tools the agent runs
# (`sh`, `git`, `npm`) are the distribution's.
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export HOME=/root

# A child, not `exec`: the trap above only runs in this process.
"${BIN}/chroot" "${SB_ROOTFS}" /usr/local/bin/node /.messagent/bundle/server.mjs
code=$?
exit "${code}"
