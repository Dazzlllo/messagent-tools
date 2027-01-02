# Linux userland sandbox bundle

The MCP server the agent talks to when the Linux sandbox is on. It runs **inside** a root filesystem — through `proot`
when the phone has no root, through `chroot` (via `su`) when it does.

```
sandbox.json          manifest (schema 2): two argv, the env, the payload hash (written by tools/pack-sandbox.sh)
server.mjs            the MCP server itself: sb_run / sb_read / sb_write / sb_ls / sb_pkg / sb_info
bin/root-launch.sh    privileged entry: private mount namespace
bin/root-inner.sh     prepares a private /dev and mounts /proc /sys, then chroots; the host bundle is not mounted
build.sh              packs dist/linux-sandbox-<version>.tar.gz
server.test.mjs       stdio behavior tests (not packed)
```

## The two argv

| backend | argv | needs |
|---|---|---|
| `root` | `${SU} -c "exec /system/bin/sh ${BUNDLE}/bin/root-launch.sh"` | a granted `su` (magisk / KernelSU / APatch) |
| `userland` | `${LIBDIR}/libproot.so -r ${ROOTFS} -0 -b /dev -b ${SANDBOX_TMP}/shm:/dev/shm -b /proc -b /sys -b ${WORKSPACE}:/workspace -b ${HOMES}:/home -w /workspace … node --input-type=module -e "$SB_SERVER_CODE"` | nothing — proot ships in the app's `jniLibs` |

The daemon picks: `rootCommand` when `-sandbox-root` found a remembered grant, otherwise `command`. proot runs with
fake uid 0 (`-0`) and `--kill-on-exit` while the host stays the app uid; `--link2symlink` emulates hard links for
package managers on app storage where Android denies `link(2)`. The MCP server marks every command with an
`SB_JOB_TOKEN` environment variable: a timeout, an MCP cancellation, server shutdown and the next server's startup
scan `/proc/*/environ` and kill only marked descendants, which catches a `setsid` or `nohup` child that escaped its
process group. `sb_run(background: true)` returns a job id; `sb_job` lists, reads, waits for and kills those jobs.
The job budget (running jobs, retained completed jobs, output cap and hard wall time) is derived from the guest's
available memory when a job is admitted, not fixed across phones. Running concurrency reserves about 1.5 GiB per
job, and each status document carries the job's current RSS for the page (observability, not a hard memory limit). Each background job also writes
`homes/<session>/.messagent/jobs/<jobID>.json|.out|.err` for the app page and the daemon; the app's per-session
`Sandbox jobs` page can Kill through a cancel request file, and the daemon can wake the owning session with a
synthetic OpenCode notice. Status files are scoped to this server instance (no cross-restart history). Ordinary foreground timeouts still kill; normal
command/job completion kills remaining token descendants, including build daemons. A stable `lockKey` on `sb_run`
rejects a second live job with the same key; it is a fallback for the project's own `flock` lock. The chroot launcher
has no `--kill-on-exit`: it scans `/proc/*/root` at startup and after the server exits and stops processes rooted in
that rootfs, without a host-wide `pkill`. This lets `sb_pkg` pass a package manager's
root check without adding capabilities. A glibc-changing `sb_pkg` transaction removes `/etc/messagent/rootfs.json` and appends a `RootFS warning:` block; the App shows it as a warning, not a failed turn. The first `sb_pkg` install initializes pacman's missing keyring and runs a full
`pacman -Syu` transaction with the requested targets; it never performs an unsupported Arch partial upgrade. Apt
install/upgrade transactions refresh with `apt-get update` first; `sb_pkg upgrade` runs `full-upgrade` for Debian and
`pacman -Syu` for Arch. When `sb_pkg` is called without a manager, it uses the one recorded in the rootfs
metadata, or the package manager the tree actually carries when that metadata is gone; `sb_info` reports the
distribution, package manager and tools it found, so the agent does not have to assume pacman. `/dev/shm` is a bind of
the separate sandbox scratch tree (`${SANDBOX_TMP}/shm`) and `TMPDIR` points at the guest's `/tmp`. The chroot launcher
opts into a private tmpfs `/dev` (device nodes plus `/dev/pts`), `/proc`, `/sys` (`SB_SANDBOX_MOUNTS=1`), binds the same
private `/dev/shm`, cleans pacman's gpg-agent at exit, and disables mounts if the ROM has no `unshare`. POSIX named
semaphores remain unavailable through proot because glibc publishes them with `link()`, which Android's SELinux policy
denies for an app on its own data files; Python's multiprocessing locks, queues and pools depend on them and fail in
this backend. POSIX shared memory without named semaphores works. The privileged launcher chowns and `restorecon`s the
rootfs around its server lifetime; files it creates as root therefore remain usable after switching back to proot.
Measured on the development phone (3000 `statSync`, same tree): proot **1.13 s**, chroot **0.19 s**.

## Placeholders

`${BUNDLE}` this directory · `${SANDBOX_TMP}` the writable proot scratch tree outside the bundle · `${ROOTFS}` the active root filesystem · `${LIBDIR}` the app's `nativeLibraryDir` ·
`${LIBALIAS}` `<root>/sandbox/lib` (the `libtalloc.so.2` alias an APK cannot ship) · `${SU}` the trusted `su` binary ·
`${APP_UID}` and `${APP_GID}` the app's numeric identity, used by the privileged launcher to normalize the rootfs. `${WORKSPACE}` the host project folder bound at `/workspace` and used as the server's default cwd. `${HOMES}` the app-private homes store bound at `/home`; the server gives each conversation its own directory there. The MCP server process itself uses `/tmp` as HOME; `sb_run` and `sb_pkg` always replace it with the conversation's HOME.
They are expanded in `command`, `rootCommand` **and** in every `env` value. The daemon replaces `${SERVER_CODE}` with
the installed `server.mjs` text; that text is data in the environment, not a guest-visible file. The guest never mounts
`${BUNDLE}`. The homes store is outside the rootfs and is kept across rootfs replacement or removal; the daemon deletes
one conversation's directory when the app permanently deletes that conversation, using the root helper when a chroot
guest left root-owned files.

## Build and install

```sh
sandbox-bundle/build.sh 2027.12                     # → sandbox-bundle/dist/linux-sandbox-2027.12.tar.gz
# on the phone (or through the app's Sandbox screen → Install a bundle):
messagentd -root <files>/opencode -sandbox-install <unpacked bundle dir>
```

Schema 1 bundles predate the private launch layout and are refused; install the current bundle instead. The bundle
payload and manifest are checked against the install lock before the runtime receives the server entry.

The root filesystem is a **separate unit** (`messagentd -sandbox-rootfs-install-tar <archive> -sandbox-rootfs-id archarm`):
it can be installed, switched and removed without touching this bundle, which is why the manifest only names it through
`${ROOTFS}`.

## Why the bundle is never copied into the rootfs

A rootfs stays an unmodified distribution, and the bundle stays replaceable: swapping the rootfs must not require a new
bundle version, and updating the MCP server must not touch a 470 MB tree. The host reads the installed bundle and
passes the server source through the environment; no launcher mounts this directory into the guest. The installed
payload and manifest are checked against the lock before the runtime is offered the server.
