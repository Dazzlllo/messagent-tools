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
# So: no mounts are made unless `SB_SANDBOX_MOUNTS=1` (the bundle manifest sets it; the root-launch fallback clears it
# when no private namespace is available). The trap below removes every mount when this process ends, because the
# process that made them is the process that cleans them up. Package-manager hooks need the pseudo-filesystems; the
# bundle therefore opts in while the launcher guards the old-ROM case.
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
: "${SB_HOMES:?root-inner needs SB_HOMES}"

BIN=/system/bin
WORKSPACE_MOUNT="${SB_ROOTFS}/workspace"
HOMES_MOUNT="${SB_ROOTFS}/home"
DEV_DIR="${SB_ROOTFS}/dev"
PTS_MOUNT="${DEV_DIR}/pts"
SHM_MOUNT="${DEV_DIR}/shm"
mounts=0
devtmpfs_mounted=0
pts_mounted=0
shm_mounted=0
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

# proot has --kill-on-exit. chroot has no such option, so identify every process whose root is this rootfs and
# stop it when the server ends, and again before a new server starts. This is deliberately scoped to the rootfs
# path: a broad pkill is known to kill unrelated hosts (for example another sshd).
rootfs_real="$("${BIN}/readlink" -f "${SB_ROOTFS}" 2>/dev/null || printf '%s' "${SB_ROOTFS}")"
kill_rootfs_processes() {
  for proc in /proc/[0-9]*; do
    pid="${proc##*/}"
    [ "${pid}" = "$$" ] && continue
    [ -r "${proc}/root" ] || continue
    root="$("${BIN}/readlink" "${proc}/root" 2>/dev/null || true)"
    [ -n "${root}" ] || continue
    if [ "${root}" = "${rootfs_real}" ] || [ "${root}" = "${SB_ROOTFS}" ]; then
      "${BIN}/kill" -9 "${pid}" 2>/dev/null || true
    fi
  done
}

unmount_all() {
  unmounted=0
  "${BIN}/umount" "${HOMES_MOUNT}" 2>/dev/null || unmounted=1
  "${BIN}/umount" "${WORKSPACE_MOUNT}" 2>/dev/null || unmounted=1
  if [ "${mounts}" = "1" ]; then
    if [ "${pts_mounted}" = "1" ]; then
      "${BIN}/umount" "${PTS_MOUNT}" 2>/dev/null || unmounted=1
    fi
    if [ "${shm_mounted}" = "1" ]; then
      "${BIN}/umount" "${SHM_MOUNT}" 2>/dev/null || unmounted=1
    fi
    if [ "${devtmpfs_mounted}" = "1" ]; then
      "${BIN}/umount" "${DEV_DIR}" 2>/dev/null || unmounted=1
    fi
    "${BIN}/umount" "${SB_ROOTFS}/sys" 2>/dev/null || unmounted=1
    "${BIN}/umount" "${SB_ROOTFS}/proc" 2>/dev/null || unmounted=1
  fi
  return "${unmounted}"
}

cleanup() {
  if [ "${cleanup_done}" = "1" ]; then
    return 0
  fi
  cleanup_done=1
  kill_rootfs_processes
  unmount_all || true
}
trap cleanup EXIT INT TERM

mkdir -p "${WORKSPACE_MOUNT}" "${SB_HOMES}" "${HOMES_MOUNT}" "${DEV_DIR}/pts" "${SHM_MOUNT}"
# A previous server may have been killed before it could stop its guest processes. Stop them before touching ownership.
kill_rootfs_processes
normalize_rootfs
normalize_workspace

if [ "${SB_SANDBOX_MOUNTS:-0}" = "1" ]; then
  mounts=1
  mkdir -p "${SB_ROOTFS}/proc" "${DEV_DIR}" "${SB_ROOTFS}/sys" "${PTS_MOUNT}" "${SHM_MOUNT}"
  "${BIN}/mount" -t proc proc "${SB_ROOTFS}/proc" 2>/dev/null || true
  "${BIN}/mount" --bind /sys "${SB_ROOTFS}/sys" 2>/dev/null || true
  # Android has no /dev/shm, and a whole-/dev bind would hide the rootfs's private directory. Give the guest a
  # private tmpfs /dev with only the nodes a chroot needs; the tmpfs and the private /dev/shm disappear on unmount.
  if "${BIN}/mount" -t tmpfs tmpfs "${DEV_DIR}" 2>/dev/null; then
    devtmpfs_mounted=1
    mkdir -p "${PTS_MOUNT}" "${SHM_MOUNT}"
    for spec in 'null c 1 3 666' 'zero c 1 5 666' 'full c 1 7 666' \
                'random c 1 8 666' 'urandom c 1 9 666' 'tty c 5 0 666' 'console c 5 1 600'; do
      set -- ${spec}
      "${BIN}/mknod" "${DEV_DIR}/$1" "$2" "$3" "$4" 2>/dev/null || true
      "${BIN}/chmod" "$5" "${DEV_DIR}/$1" 2>/dev/null || true
    done
    if [ -d /dev/pts ]; then
      if "${BIN}/mount" --bind /dev/pts "${PTS_MOUNT}" 2>/dev/null; then
        pts_mounted=1
      fi
    fi
    ln -sf /proc/self/fd "${DEV_DIR}/fd" 2>/dev/null || true
    ln -sf /proc/self/fd/0 "${DEV_DIR}/stdin" 2>/dev/null || true
    ln -sf /proc/self/fd/1 "${DEV_DIR}/stdout" 2>/dev/null || true
    ln -sf /proc/self/fd/2 "${DEV_DIR}/stderr" 2>/dev/null || true
    ln -sf pts/ptmx "${DEV_DIR}/ptmx" 2>/dev/null || true
    if [ -n "${SB_SANDBOX_TMP:-}" ]; then
      mkdir -p "${SB_SANDBOX_TMP}/shm"
      if "${BIN}/mount" --bind "${SB_SANDBOX_TMP}/shm" "${SHM_MOUNT}" 2>/dev/null; then
        shm_mounted=1
      fi
    fi
  fi
fi

# The workspace and the homes store are the only host trees shared with the guest; the runtime database and the host
# bundle remain outside. The MCP server source arrives in SB_SERVER_CODE, so the guest never reads or writes a host
# launch file.
if ! "${BIN}/mount" --bind "${SB_WORKSPACE}" "${WORKSPACE_MOUNT}"; then
  echo "root-inner: could not bind the workspace into ${WORKSPACE_MOUNT}" >&2
  exit 1
fi
if ! "${BIN}/mount" --bind "${SB_HOMES}" "${HOMES_MOUNT}"; then
  echo "root-inner: could not bind the homes store into ${HOMES_MOUNT}" >&2
  exit 1
fi

# The guest's own PATH, not Android's: inside the rootfs `/system/bin` does not exist, and the tools the agent runs
# (`sh`, `git`, `npm`) are the distribution's.
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export HOME=/tmp
export SB_SERVER_CODE

# A child, not `exec`: the cleanup and the post-exit normalization belong to this process. The subshell gives the
# guest its working directory without moving this process onto a mount that cleanup must unmount.
code=0
( cd "${WORKSPACE_MOUNT}" && "${BIN}/chroot" "${SB_ROOTFS}" /bin/sh -c 'exec /usr/local/bin/node --input-type=module -e "$SB_SERVER_CODE"' ) || code=$?

# The proot backend uses --kill-on-exit; chroot has no equivalent. The chroot server has exited, so stop every
# remaining process whose root is this rootfs, including a build that called setsid, before any cleanup of mounts.
kill_rootfs_processes

# A package keyring initialization can leave a
# pacman-key gpg-agent behind, so stop the one rooted at pacman's keyring before tearing down /proc and /dev.
# Other agents (for example a user's ~/.gnupg) are not touched.
if [ -x "${SB_ROOTFS}/usr/bin/gpgconf" ]; then
  "${BIN}/chroot" "${SB_ROOTFS}" /usr/bin/env -i     PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin     HOME=/tmp LANG=C.UTF-8 TERM=dumb     /usr/bin/gpgconf --homedir /etc/pacman.d/gnupg --kill gpg-agent >/dev/null 2>&1 || true
fi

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
