# Linux userland sandbox bundle

The MCP server the agent talks to when the Linux sandbox is on. It runs **inside** a root filesystem — through `proot`
when the phone has no root, through `chroot` (via `su`) when it does.

```
sandbox.json          manifest: two argv, the env, the payload hash (written by tools/pack-sandbox.sh)
server.mjs            the MCP server itself: sb_run / sb_read / sb_write / sb_ls / sb_info / sb_pkg
bin/root-launch.sh    privileged entry: private mount namespace
bin/root-inner.sh     binds /dev /proc /sys + this bundle, then chroot
build.sh              packs dist/linux-sandbox-<version>.tar.gz
server.test.mjs       stdio behavior tests (not packed)
```

## The two argv

| backend | argv | needs |
|---|---|---|
| `root` | `${SU} -c "exec /system/bin/sh ${BUNDLE}/bin/root-launch.sh"` | a granted `su` (magisk / KernelSU / APatch) |
| `userland` | `${LIBDIR}/libproot.so -r ${ROOTFS} -b /dev -b /proc -b /sys -b ${BUNDLE} … node server.mjs` | nothing — proot ships in the app's `jniLibs` |

The daemon picks: `rootCommand` when `-sandbox-root` found a remembered grant, otherwise `command`. A declined dialog
downgrades speed, never function. Measured on the development phone (3000 `statSync`, same tree): proot **1.13 s**,
chroot **0.19 s**.

## Placeholders

`${BUNDLE}` this directory · `${ROOTFS}` the active root filesystem · `${LIBDIR}` the app's `nativeLibraryDir` ·
`${LIBALIAS}` `<root>/sandbox/lib` (the `libtalloc.so.2` alias an APK cannot ship) · `${SU}` the trusted `su` binary.
They are expanded in `command`, `rootCommand` **and** in every `env` value.

## Build and install

```sh
sandbox-bundle/build.sh 2026.10                     # → sandbox-bundle/dist/linux-sandbox-2026.10.tar.gz
# on the phone (or through the app's Sandbox screen → Install a bundle):
messagentd -root <files>/opencode -sandbox-install <unpacked bundle dir>
```

The root filesystem is a **separate unit** (`messagentd -sandbox-rootfs-install-tar <archive> -sandbox-rootfs-id archarm`):
it can be installed, switched and removed without touching this bundle, which is why the manifest only names it through
`${ROOTFS}`.

## Why the bundle is never copied into the rootfs

A rootfs stays an unmodified distribution, and the bundle stays replaceable: swapping the rootfs must not require a new
bundle version, and updating the MCP server must not touch a 470 MB tree. The privileged launcher binds this directory
into the chroot at `/.messagent/bundle` for exactly one process tree.
