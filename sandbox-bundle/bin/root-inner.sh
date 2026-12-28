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
#
# # Files created here must remain usable by proot
#
# This backend runs as real uid 0. A file it creates therefore has host owner 0 and the SELinux label of the root
# manager (`app_data_file:s0`), while proot runs as the app uid with the app's own MLS categories
# (`app_data_file:s0:c…`). Switching backends would then leave the file unreadable or unwritable in proot even though
# it sits under an app-writable directory. Chown and restorecon run before the mounts are created and again after the
# mounts are gone, when this process has just stopped the only writer. The app uid arrives in SB_APP_UID/SB_APP_GID;
# an older daemon can still work through the owner of the rootfs root, which is the app when the daemon installed it.
set -eu

: "${SB_ROOTFS:?root-inner needs SB_ROOTFS}"
: "${SB_SERVER_CODE:?root-inner needs SB_SERVER_CODE}"
: "${SB_WORKSPACE:?root-inner needs SB_WORKSPACE}"

BIN=/system/bin
WORKSPACE_MOUNT="${SB_ROOTFS}/workspace"
mounts=0
cleanup_done=0

# A numeric identity only: an unknown placeholder from an older daemon must not reach chown as a string.
app_uid="${SB_APP_UID:-}"
app_gid="${SB_APP_GID:-}"
if [ -z "${app_uid}" ] || [ -z "${app_gid}" ]; then
  app_uid="$("${BIN}/stat" -c '%u' "${SB_ROOTFS}" 2>/dev/null || true)"
  app_gid="$("${BIN}/stat" -c '%g' "${SB_ROOTFS}" 2>/dev/null || true)"
fi
case "${app_uid}" in ''|*[!0-9]*) app_uid="" ;; esac
case "${app_gid}" in ''|*[!0-9]*) app_gid="" ;; esac

normalize_rootfs() {
  if [ -z "${app_uid}" ] || [ -z "${app_gid}" ]; then
    return 0
  fi
  "${BIN}/chown" -hR "${app_uid}:${app_gid}" "${SB_ROOTFS}" >/dev/null 2>&1 \
    || echo "root-inner: could not normalize ownership of ${SB_ROOTFS}" >&2
  # -D includes /data/data, which is the host path behind /data/user/0. Without it restorecon accepts the tree and
  # relabels nothing, leaving the app's MLS categories absent exactly where proot needs them.
  "${BIN}/restorecon" -R -D "${SB_ROOTFS}" >/dev/null 2>&1 \
    || echo "root-inner: could not restore the SELinux labels of ${SB_ROOTFS}" >&2
}

normalize_workspace() {
  if [ -z "${app_uid}" ] || [ -z "${app_gid}" ]; then
    return 0
  fi
  "${BIN}/chown" -hR "${app_uid}:${app_gid}" "${SB_WORKSPACE}" >/dev/null 2>&1 \
    || echo "root-inner: could not normalize ownership of ${SB_WORKSPACE}" >&2
  "${BIN}/restorecon" -R -D "${SB_WORKSPACE}" >/dev/null 2>&1 \
    || echo "root-inner: could not restore the SELinux labels of ${SB_WORKSPACE}" >&2
}

unmount_all() {
  unmounted=0
  "${BIN}/umount" "${WORKSPACE_MOUNT}" 2>/dev/null || unmounted=1
  if [ "${mounts}" = "1" ]; then
    "${BIN}/umount" "${SB_ROOTFS}/sys" 2>/dev/null || unmounted=1
    "${BIN}/umount" "${SB_ROOTFS}/dev" 2>/dev/null || unmounted=1
    "${BIN}/umount" "${SB_ROOTFS}/proc" 2>/dev/null || unmounted=1
  fi
  return "${unmounted}"
}

cleanup() {
  if [ "${cleanup_done}" = "1" ]; then
    return 0
  fi
  cleanup_done=1
  unmount_all || true
}
trap cleanup EXIT INT TERM

mkdir -p "${WORKSPACE_MOUNT}" "${SB_ROOTFS}/dev/shm"
normalize_rootfs
normalize_workspace

if [ "${SB_SANDBOX_MOUNTS:-0}" = "1" ]; then
  mounts=1
  mkdir -p "${SB_ROOTFS}/proc" "${SB_ROOTFS}/dev" "${SB_ROOTFS}/sys"
  "${BIN}/mount" -t proc proc "${SB_ROOTFS}/proc" 2>/dev/null || true
  "${BIN}/mount" --bind /dev "${SB_ROOTFS}/dev" 2>/dev/null || true
  "${BIN}/mount" --bind /sys "${SB_ROOTFS}/sys" 2>/dev/null || true
fi

# The workspace bind is the one project folder shared with the host; HOME, the runtime database and the host bundle
# remain outside the guest. The MCP server source arrives in SB_SERVER_CODE, so the guest never reads or writes a
# host launch file.
if ! "${BIN}/mount" --bind "${SB_WORKSPACE}" "${WORKSPACE_MOUNT}"; then
  echo "root-inner: could not bind the workspace into ${WORKSPACE_MOUNT}" >&2
  exit 1
fi

# The guest's own PATH, not Android's: inside the rootfs `/system/bin` does not exist, and the tools the agent runs
# (`sh`, `git`, `npm`) are the distribution's.
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export HOME=/root
export SB_SERVER_CODE

# A child, not `exec`: the cleanup and the post-exit normalization belong to this process. The subshell gives the
# guest its working directory without moving this process onto a mount that cleanup must unmount.
code=0
( cd "${WORKSPACE_MOUNT}" && "${BIN}/chroot" "${SB_ROOTFS}" /bin/sh -c 'exec /usr/local/bin/node --input-type=module -e "$SB_SERVER_CODE"' ) || code=$?

# A recursive chown/restorecon must never walk into a still-mounted /proc, /dev or /sys. Normalize only after every
# mount this process created is gone; if one cannot be removed, leave the tree untouched and say so.
if unmount_all; then
  normalize_rootfs
  normalize_workspace
else
  echo "root-inner: mounts remain; skipped ownership normalization" >&2
fi
cleanup_done=1
exit "${code}"
