# Messagent tools

This repository only contains automated build inputs and workflows for the **tool artifacts** the
Messagent phone app downloads at runtime:

- `runtime-<version>.tar.gz` — the opencode runtime compiled for Android aarch64/bionic, including its `bin/rg`
- `linux-sandbox-<version>.tar.gz` — the Linux userland MCP server bundle
- `rootfs-<id>-<version>.tar.gz` — a Debian stable or Arch Linux ARM aarch64 rootfs with the current official Node build embedded

The main application source is maintained separately and will be published in its own repository
after it is finished. No app source, APK, signing material, or user data belongs here.

Node toolchains are not built or hosted here: the app reads Node's official release page directly
(`https://nodejs.org/dist/latest/SHASUMS256.txt`).

## Automated builds

All four build workflows can be started manually (`workflow_dispatch`). The scheduled `upstream-watchdog` calls
`runtime-android` and `rootfs-archarm` when their upstream inputs change; `sandbox-bundle` and `rootfs-debian` remain
manual. No upstream webhook starts a build.

| Workflow | Inputs | Output |
|---|---|---|
| `runtime-android` | `opencode_tag` (default `v2.5.1`), `bun_version` (default `1.4.5`), `ripgrep_version` (default `15.1.0`), `publish` | builds the bionic runtime, compiles the pinned ripgrep as `bin/rg`, verifies the Android ELF interpreter, and packs `runtime-<ver>.tar.gz`; `publish=true` uploads it to the release `runtime-v<ver>` |
| `sandbox-bundle` | `version` (default `2027.6`), `publish` | packs `linux-sandbox-<ver>.tar.gz` from `sandbox-bundle/`; `publish=true` uploads it to the release `sandbox-<ver>` |
| `rootfs-archarm` | `version`, `node_version`, `upstream_fingerprint`, `publish` | downloads Arch Linux ARM aarch64 latest + official Node linux-arm64, removes boot-only packages (`linux-aarch64`, firmware, mkinitcpio) from the package database, prunes docs/firmware, installs the guest statx mount-id shim, packs `rootfs-archarm-<ver>.tar.gz`; `publish=true` uploads it to the release `rootfs-archarm-<ver>` |
| `rootfs-debian` | `version`, `suite` (default `trixie`), `node_version`, `upstream_fingerprint`, `publish` | bootstraps Debian stable arm64 with debootstrap through qemu-user, keeps the package copyright notices, prunes docs/man/locales/kernel files, installs the guest statx mount-id shim, packs `rootfs-debian-<ver>.tar.gz`; `publish=true` uploads it to the release `rootfs-debian-<ver>` |
| `upstream-watchdog` | scheduled hourly at minute 23 UTC | checks opencode's latest release (builds runtime if its release asset is absent), Node latest (rootfs rebuilds on the next hourly check when the Node version changes) and Arch Linux ARM latest (rootfs rebuilds after a full month only when the upstream fingerprint changes), then calls the relevant reusable build workflow |

When `publish` is false the archive is available as a GitHub Actions artifact for 14 days.
The app reads releases through the GitHub releases API and verifies each downloaded archive
against the release asset's `sha256` digest; no catalog file is needed.

A successful publish prunes older releases of that artifact type, so the runtime, sandbox bundle and rootfs release
lists hold only the newest version.

## Local builds

```sh
# runtime (builds the pinned ripgrep unless RIPGREP_ANDROID points at a local binary)
bash tools/build-runtime-android.sh --out "$PWD/.cache/runtime-line"
# -> .cache/runtime-line/artifacts/runtime-<ver>.tar.gz

# sandbox bundle
node --test sandbox-bundle/server.test.mjs
bash sandbox-bundle/build.sh 2027.6
# -> sandbox-bundle/dist/linux-sandbox-2027.6.tar.gz

# rootfs (Arch Linux ARM aarch64 latest + current official Node)
bash tools/build-rootfs-archarm.sh --version 2026.12.17.0945 --out "$PWD/.cache/rootfs"
# -> .cache/rootfs/rootfs-archarm-2026.12.17.0945.tar.gz

# rootfs (Debian stable arm64 + current official Node; needs root and a qemu-aarch64 binfmt handler)
sudo bash tools/build-rootfs-debian.sh --version 2027.01.02.1200 --suite trixie --out "$PWD/.cache/rootfs"
# -> .cache/rootfs/rootfs-debian-2027.01.02.1200.tar.gz
```

Release versions carry the UTC build date and time (`YYYY.MM.DD.HHMM-<fingerprint8>`). The time component orders
several builds made on the same day, which the app's version comparison relies on; a same-day Node rebuild therefore
reports as a newer rootfs instead of tying with the installed build.

The rootfs keeps upstream's mirrorlist and HoldPkg untouched. It has no `IgnorePkg` holds: the container never boots
a kernel, so the build removes `linux-aarch64`, every `linux-firmware*` package, `mkinitcpio` and
`mkinitcpio-busybox` from the pacman database before packing. That avoids turning later Arch upgrades into an
unsupported partial upgrade (glibc is the usual casualty). The whole rootfs tree is the base-update unit: updating the
base means replacing the rootfs, not holding individual packages. For pure-proot use the build also disables pacman's
sandbox and CheckSpace checks and prevents updates from re-extracting trimmed docs/locales/kernel files via
`NoExtract`. glibc and the systemd family are intentionally not pinned and can follow full updates. Headers and shared
libraries are kept so development tooling remains usable; `/usr/lib/systemd` is retained because its shared library is
needed by the package manager's systemd-sysusers and systemd-tmpfiles hooks. Node is placed at `/opt/node-runtime`
with `/usr/local/bin` links, and `/etc/resolv.conf` is static because proot has no systemd-resolved. Each build reads
the target's glibc package version, records it in `/etc/messagent/rootfs.json` (with `minKernel` from
`tools/rootfs-archarm-glibc.json`) and warns when it differs from the accepted baseline; it does not fail the build,
because the warning is for compatibility tracking, not a user-facing gate.

The rootfs also ships `/usr/lib/libmessagent-mntid.so` in `/etc/ld.so.preload`. Android kernels before 5.8 (and
proot's missing name_to_handle_at) leave systemd 256+'s statx-based path chasing without a mount id; the shim fills
that field from the device number. It is a no-op on newer kernels. The build needs an aarch64 glibc cross compiler
(`MNTID_CC`, default `aarch64-linux-gnu-gcc`); the GitHub workflow installs `gcc-aarch64-linux-gnu` and `libc6-dev-arm64-cross`.

The Debian builder uses `debootstrap --foreign` and qemu-user to run the target's maintainer scripts. It needs root
(or passwordless `sudo`), `debootstrap`, `qemu-user-static` with the `qemu-aarch64` binfmt handler, and the same
aarch64 cross compiler for the shim. The image carries the same embedded Node, static resolver and mount-id shim. It
has no kernel or firmware, keeps `/usr/share/doc/*/copyright`, runs apt as the guest root for proot, and records the
requested codename in its sources list. `/etc/dpkg/dpkg.cfg.d/99messagent` stops later package transactions from
restoring the trimmed documentation and locales. Its `/etc/messagent/rootfs.json` records `distro`, `distroVersion`,
`suite` and `packageManager: apt`; `tools/rootfs-debian-glibc.json` holds the accepted suite and glibc upstream version,
and a change is a build warning rather than a failure. Debian and Arch rootfs releases are separate
(`rootfs-debian-*` and `rootfs-archarm-*`).

`upstream-watchdog` can be run manually with `workflow_dispatch`. Rootfs rebuilds have two triggers:

- a new Node version triggers a rebuild on the next hourly check (the app reads Node's release page directly, so the
  Downloads page can show the Node update before the rootfs release is rebuilt);
- at least one calendar month after the previous rootfs release, a changed upstream fingerprint (Arch Linux ARM
  `Last-Modified`/`ETag` plus Node version) rebuilds to pick up Arch Linux ARM updates.

A full month with an unchanged fingerprint is skipped, so the monthly check does not publish an identical
release. The release notes record `Node: v<version>` and the same upstream fingerprint. The opencode watch uses
the latest non-prerelease release tag and skips when `runtime-v<tag>` already has its asset.

The runtime build needs `git`, `python3`, `tar`, `sha256sum`, and the pinned `bun` version (the
workflow installs it). The bundle build and its MCP server tests need `node`. The rootfs build needs
`gpg`: it pins the Arch Linux ARM signing fingerprint and verifies both the upstream tarball signature
and Node's published SHA-256 before unpacking either. It also needs an aarch64 glibc cross compiler for the
mount-id shim (`MNTID_CC`; the workflow installs `gcc-aarch64-linux-gnu` and its `libc6-dev-arm64-cross` headers), a host `pacman` (the workflow
installs `pacman-package-manager`) to edit the image's package database, and root or unprivileged user/mount
namespaces (`unshare`) so the host hooks stay out of the target transaction. On x86_64 hosts `HOST_CC`
(default `cc`) builds the tiny no-op ldconfig used only during that transaction. The Debian build additionally needs
root for debootstrap's chroot and an active `qemu-aarch64` binfmt handler.

The watchdog retries transient transport failures. Its Arch Linux ARM metadata check tries both official
redirectors before failing, so one unreachable GeoIP mirror does not discard an hourly run.

## Device regression list after a runtime update

1. `opencode --version` and `/api/info` report the new version.
2. Phone MCP tools still connect (`/api/mcp` shows `phone` connected).
3. Sandbox tools (`sb_run`, ...) still work when a bundle/rootfs is installed.
4. `/api/skill` and `/api/command` still answer.
5. A failed start rolls back to the previous runtime slot.
6. A fresh `opencode.log` has no new `failed to watch directory` EACCES lines for `/`, `/data` or `/data/data`, and no
   new `watcher backend not supported` lines.

## License

AGPL-3.0-only for this repository, see `LICENSE`; source file headers carry the same SPDX
identifier. The built artifacts also contain or aggregate upstream components with their own
licences; see `NOTICE`, `docs/LICENSE-MATRIX.md` and `third-party/`.
