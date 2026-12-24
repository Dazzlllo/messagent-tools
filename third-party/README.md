# Third-party licence texts

The files in this directory are verbatim upstream licence notices for components that are built
into or published with this repository's artifacts. They are not edited by this project.

| Directory | Component |
|---|---|
| `opencode/` | opencode runtime (MIT) |
| `bun/` | Bun (MIT notice, with the JavaScriptCore/WebKit LGPL-2 section and the relinking route) |
| `ripgrep/` | ripgrep (Unlicense and MIT texts) |
| `node/` | Node.js (the upstream `LICENSE`, including its third-party section) |

Arch Linux ARM has no single project-wide licence text here: its rootfs is an aggregate of
packages, each with its own licence. Those package licence files stay in the rootfs under
`/usr/share/licenses`, and the package metadata stays in the pacman database.

`third-party/node/LICENSE` is the upstream reference copy. Each rootfs build downloads the official
Node.js linux-arm64 release; that release keeps its own `LICENSE` at `/opt/node-runtime/LICENSE` in
the archive.

Refresh these texts when a pinned upstream component changes. The component table and source
routes are in `../NOTICE` and `../docs/LICENSE-MATRIX.md`.
