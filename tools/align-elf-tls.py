#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Check or raise the PT_TLS alignment of AArch64 Android ELF files.

Bionic rejects an executable whose TLS segment is aligned below 64 bytes on arm64, and it also
rejects a TLS segment whose p_vaddr is not aligned to p_align (the loader reports the difference as
"skew"). Some Rust linker paths still emit p_align=8 when targeting an API level below 29; this
raises the program-header alignment (the same repair termux-elf-cleaner applies) only when the
p_vaddr can satisfy the raised alignment. A non-zero skew cannot be repaired by changing p_align:
relink with a 64-byte aligned TLS section instead.

Usage:
    tools/align-elf-tls.py FILE...          patch underaligned AArch64 ELF files in place
    tools/align-elf-tls.py --check FILE...  fail when any file is underaligned
"""
import os
import struct
import sys

PT_TLS = 7
EM_AARCH64 = 183
MIN_TLS_ALIGN = 64
PHDR_ALIGN_OFFSET = 48


def inspect(path):
    data = bytearray(open(path, "rb").read())
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        raise SystemExit(f"{path}: not a little-endian ELF64 file")
    machine = struct.unpack_from("<H", data, 18)[0]
    if machine != EM_AARCH64:
        raise SystemExit(f"{path}: not AArch64 (e_machine={machine})")
    phoff = struct.unpack_from("<Q", data, 32)[0]
    phentsize = struct.unpack_from("<H", data, 54)[0]
    phnum = struct.unpack_from("<H", data, 56)[0]
    if phentsize < 56 or phoff + phentsize * phnum > len(data):
        raise SystemExit(f"{path}: invalid program-header table")
    tls = []
    for i in range(phnum):
        base = phoff + i * phentsize
        p_type = struct.unpack_from("<I", data, base)[0]
        if p_type == PT_TLS:
            vaddr = struct.unpack_from("<Q", data, base + 16)[0]
            align = struct.unpack_from("<Q", data, base + 48)[0]
            tls.append((base, vaddr, align))
    return data, tls


def main(argv):
    check = False
    files = []
    for arg in argv[1:]:
        if arg == "--check":
            check = True
        else:
            files.append(arg)
    if not files:
        raise SystemExit(__doc__)

    failures = []
    for path in files:
        data, tls = inspect(path)
        if not tls:
            print(f"ok (no TLS): {path}")
            continue
        changed = False
        for base, vaddr, align in tls:
            if align < MIN_TLS_ALIGN:
                if vaddr % MIN_TLS_ALIGN != 0:
                    failures.append(path)
                    print(
                        f"FAIL (TLS p_align {align} < {MIN_TLS_ALIGN}, vaddr {vaddr:#x} skew "
                        f"{vaddr % MIN_TLS_ALIGN:#x}): {path} — relink with a 64-byte aligned TLS section",
                        file=sys.stderr,
                    )
                    continue
                if check:
                    failures.append(path)
                    print(f"FAIL (TLS p_align {align} < {MIN_TLS_ALIGN}): {path}", file=sys.stderr)
                    continue
                struct.pack_into("<Q", data, base + PHDR_ALIGN_OFFSET, MIN_TLS_ALIGN)
                changed = True
                print(f"aligned TLS {align} -> {MIN_TLS_ALIGN}: {path}")
                continue
            if align == 0 or align & (align - 1) != 0:
                failures.append(path)
                print(f"FAIL (TLS p_align {align} is not a power of two): {path}", file=sys.stderr)
                continue
            if vaddr % align != 0:
                failures.append(path)
                print(
                    f"FAIL (TLS p_vaddr {vaddr:#x} skew {vaddr % align:#x} at align {align}): {path} — "
                    "relink with a 64-byte aligned TLS section",
                    file=sys.stderr,
                )
                continue
            print(f"ok (TLS {align}, skew 0): {path}")
        if not check and changed:
            mode = os.stat(path).st_mode
            tmp = f"{path}.tls.tmp"
            with open(tmp, "wb") as out:
                out.write(data)
            os.chmod(tmp, mode)
            os.replace(tmp, path)

    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
