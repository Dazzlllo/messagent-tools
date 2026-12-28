#!/system/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
#
# Entry point of the **privileged** backend.
#
# `sandbox.json` names this script as `rootCommand`, and the daemon only chooses it when the user granted root
# (`privsu`); otherwise the same bundle runs through `${LIBDIR}/libproot.so`. The script itself is reached as
# `/system/bin/sh <path>` — an interpreter — because Android refuses to execute files under the app's data directory.
#
# Why a mount namespace: the inner script has to bind /dev, /proc, /sys and the workspace into the root filesystem, and
# on modern Android those mounts would otherwise land in the *global* mount table and outlive the sandbox (the next
# start would find `proc` already mounted, and a rootfs switch would inherit the previous one's binds). The host bundle
# stays outside the guest; the MCP server source arrives in the environment.
#
# Absolute `/system/bin/*` paths on purpose: the sandbox's own `PATH` (set in `sandbox.json`) points at the guest's
# directories, and looking up `unshare` through it would find nothing.
set -eu

: "${SB_BUNDLE:?root-launch needs SB_BUNDLE}"
: "${SB_ROOTFS:?root-launch needs SB_ROOTFS}"

if [ -x /system/bin/unshare ]; then
  exec /system/bin/unshare -m /system/bin/sh "${SB_BUNDLE}/bin/root-inner.sh"
fi

# No `unshare` (very old or stripped ROM): the mounts still work, they just leak into the global table. Logged, because
# the symptom — "a rootfs switch kept the old /proc" — is otherwise unexplainable.
echo "root-launch: unshare is missing, mounts will not be private" >&2
exec /system/bin/sh "${SB_BUNDLE}/bin/root-inner.sh"
