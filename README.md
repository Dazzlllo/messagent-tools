# Messagent tools

This repository only contains automated build inputs and workflows for the **tool artifacts** the
Messagent phone app downloads at runtime:

- `runtime-<version>.tar.gz` — the opencode runtime compiled for Android aarch64/bionic
- `linux-sandbox-<version>.tar.gz` — the Linux userland MCP server bundle

The main application source is maintained separately and will be published in its own repository
after it is finished. No app source, APK, signing material, or user data belongs here.

Node toolchains are not built or hosted here: the app reads Node's official release page directly
(`https://nodejs.org/dist/latest/SHASUMS256.txt`).

## Automated builds

Both workflows are manual (`workflow_dispatch`); nothing runs because an upstream project changed.

| Workflow | Inputs | Output |
|---|---|---|
| `runtime-android` | `opencode_tag` (default `v2.5.1`), `bun_version` (default `1.4.5`), `publish` | builds the bionic runtime, verifies its Android ELF interpreter and packs `runtime-<ver>.tar.gz`; `publish=true` uploads it to the release `runtime-v<ver>` |
| `sandbox-bundle` | `version` (default `2026.9`), `publish` | packs `linux-sandbox-<ver>.tar.gz` from `sandbox-bundle/`; `publish=true` uploads it to the release `sandbox-<ver>` |

When `publish` is false the archive is available as a GitHub Actions artifact for 14 days.
The app reads releases through the GitHub releases API and verifies each downloaded archive
against the release asset's `sha256` digest; no catalog file is needed.

## Local builds

```sh
# runtime
bash tools/build-runtime-android.sh --out "$PWD/.cache/runtime-line"
# -> .cache/runtime-line/artifacts/runtime-<ver>.tar.gz + runtime-entry.json

# sandbox bundle
bash sandbox-bundle/build.sh 2026.9
# -> sandbox-bundle/dist/linux-sandbox-2026.9.tar.gz
```

The runtime build needs `git`, `python3`, `tar`, `sha256sum`, and the pinned `bun` version (the
workflow installs it). The bundle build needs `node`.

## Device regression list after a runtime update

1. `opencode --version` and `/api/info` report the new version.
2. Phone MCP tools still connect (`/api/mcp` shows `phone` connected).
3. Sandbox tools (`sb_run`, ...) still work when a bundle/rootfs is installed.
4. `/api/skill` and `/api/command` still answer.
5. A failed start rolls back to the previous runtime slot.

## License

AGPL-3.0-only, see `LICENSE`; source file headers carry the same SPDX identifier.
