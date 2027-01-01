# Licences for Messagent tools

## Project licence

`messagent-tools` is licensed under **AGPL-3.0-only**. Root `LICENSE` is the full AGPLv3 text,
every project source file carries `SPDX-License-Identifier: AGPL-3.0-only`, and root `NOTICE` states
it. The project licence covers the build recipes, workflows, packers, the sandbox MCP server and the
documentation.

## Published artifacts

The workflows build standalone artifacts from upstream components. The upstream components keep
their own licences. They are not relicensed by this project.

| Artifact | Component | Licence | Source route |
|---|---|---|---|
| `runtime-*.tar.gz` | opencode | MIT | <https://github.com/anomalyco/opencode> |
| `runtime-*.tar.gz` | Bun | MIT; embedded JavaScriptCore/WebKit is LGPL-2 and further static libraries are listed upstream | <https://github.com/oven-sh/bun> |
| `runtime-*.tar.gz` | ripgrep | Unlicense OR MIT | <https://github.com/BurntSushi/ripgrep> |
| `runtime-*.tar.gz` | opencode-pty (when built) | MIT | <https://github.com/anomalyco/opencode> |
| `rg-*-arm64-android` | ripgrep | Unlicense OR MIT | <https://github.com/BurntSushi/ripgrep> |
| `rootfs-archarm-*.tar.gz` | Arch Linux ARM packages | per package | <https://archlinuxarm.org> and the Arch Linux package sources |
| `rootfs-archarm-*.tar.gz` | Node.js | MIT plus the third-party licences in Node's `LICENSE` | <https://github.com/nodejs/node> |
| `rootfs-archarm-*.tar.gz` | Messagent mount-id shim | AGPL-3.0-only | `tools/messagent-mntid.c` in this repository |
| `rootfs-debian-*.tar.gz` | Debian packages | per package | <https://www.debian.org> and the Debian package sources |
| `rootfs-debian-*.tar.gz` | Node.js | MIT plus the third-party licences in Node's `LICENSE` | <https://github.com/nodejs/node> |
| `rootfs-debian-*.tar.gz` | Messagent mount-id shim | AGPL-3.0-only | `tools/messagent-mntid.c` in this repository |
| `linux-sandbox-*.tar.gz` | project code | AGPL-3.0-only | this repository |

Build tools, shell dependencies, Rust, the Android NDK and GitHub Actions are not published in the
artifacts.

## Root filesystem

The rootfs is an aggregate of Arch Linux ARM or Debian packages with the official Node.js linux-arm64
release, the project's mount-id shim (`tools/messagent-mntid.c`) and build-time configuration changes.
It is not a single licensed work. The builds remove documentation, locales and boot/kernel files. The
Arch image keeps `/usr/share/licenses` and its pacman database; the Debian image keeps each package's
`/usr/share/doc/*/copyright` and its dpkg database. Node's upstream `LICENSE` is kept at
`/opt/node-runtime/LICENSE`.

The rootfs and the runtime are installed separately from the phone app. Their upstream licences
continue to apply to the parts they contain.

## Licence text locations

| Component | Text |
|---|---|
| opencode | `third-party/opencode/LICENSE` |
| Bun | `third-party/bun/LICENSE.md` |
| ripgrep | `third-party/ripgrep/UNLICENSE`, `third-party/ripgrep/LICENSE-MIT` |
| Node.js | `third-party/node/LICENSE` |
| Arch Linux ARM packages | licence files inside the rootfs and the upstream package sources |
| Debian packages | `/usr/share/doc/*/copyright` inside the rootfs and the upstream package sources |

`third-party/README.md` explains how those copies are maintained.

## Adding or changing a component

Record the component, its licence and its source route here and in `NOTICE`; add its upstream
licence text under `third-party/` when the repository redistributes it. Do not copy unlicensed
source into this repository. Run `node tools/licence-guard.mjs` after the change.
