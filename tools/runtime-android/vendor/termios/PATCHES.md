# termios, patched for bionic

`termios` 0.2.2 (crates.io, MIT) is vendored here so `bun-pty`'s `rust-pty` can be built for `aarch64-linux-android`.

## Why

`rust-pty` → `portable-pty` → `serial` → `serial-unix` → `termios`. The crate is only used by the serial-port
module, which a pty never touches, but Cargo compiles it anyway and 0.2.2 gates its entire OS layer on
`#[cfg(target_os = "linux")]`. On Android that cfg is false, so the crate has no `os::target` at all and the build
stops 28 errors deep. Bumping it is not an option: 0.2.2 is what the pinned `serial-unix` 0.4 asks for, and we want
`rust-pty` to be the bytes upstream `bun-pty` v0.4.11 describes.

## What changed

Two files, both marked in place:

- `src/os/mod.rs` — `target_os = "android"` selects the `linux` module, since bionic is a linux libc and the ioctl
  interface it exposes is the kernel's line discipline.
- `src/os/linux.rs` — `struct termios` keeps glibc's shape (32 control characters, trailing `ispeed`/`ospeed`) except
  on Android, where it takes bionic's: 19 control characters, no speed fields. The control-character *indices* above
  it are already the asm-generic ones, so nothing else moves.

The `termios` layout is the only place where "Android is Linux" is not true for this crate, and getting it wrong would
mean a `tcgetattr` that writes into the wrong offsets. Nothing in `rust-pty` reaches those calls (its serial module is
dead code here), so the fields are trimmed for correctness rather than for a symptom.

## Provenance

Unmodified upstream sources plus the two edits above; the crate's own LICENSE sits next to this file.
