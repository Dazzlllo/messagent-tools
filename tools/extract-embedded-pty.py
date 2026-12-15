#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Extract the persistent-PTY helper that is embedded inside the opencode runtime.

opencode ships `opencode-pty` as a file inside its own single-file bundle and, on first use, writes it to
`$HOME/.cache/opencode/bin/opencode-pty/<version>-<sha16>/opencode-pty` and execs it from there. Android
denies that: an app may only execute files under `nativeLibraryDir` (SELinux `execute_no_trans` on
`app_data_file`), so the helper has to be staged as a native library like the runtime itself (S-010) and
handed to the runtime through `OPENCODE_PTY_BIN` (S-023).

The expected digest is not hardcoded here: it is read out of the runtime's own bundle table, so this tool
cannot silently stage a different build than the one being shipped. The blob is located by matching that
digest, which also proves the extraction is byte-exact.

usage: extract-embedded-pty.py <runtime-binary> <output-path>
"""
import hashlib
import mmap
import re
import struct
import sys

ELF_MAGIC = b"\x7fELF\x02\x01\x01"  # 64-bit, little-endian, ELF v1
# The bundle table entry for the helper: `var Li={path:s_,version:"0.6.0",sha256:"3545…"};`
TABLE_RE = re.compile(rb'path:s_,version:"([^"]+)",sha256:"([0-9a-f]{64})"')


def expected_digest(blob):
    m = TABLE_RE.search(blob)
    if not m:
        raise SystemExit("no embedded opencode-pty table entry found; the runtime layout changed")
    return m.group(1).decode(), m.group(2).decode()


def candidate_sizes(blob, off):
    """Possible image sizes for a static ELF at `off`: end of segments and end of section headers.

    A stripped static binary keeps its section-header table at the tail, so the higher of the two is the
    real file length; both are tried because the digest, not this arithmetic, is what decides.
    """
    if blob[off : off + 4] != b"\x7fELF":
        return []
    limit = len(blob) - off
    e_phoff = struct.unpack_from("<Q", blob, off + 0x20)[0]
    e_phentsize = struct.unpack_from("<H", blob, off + 0x36)[0]
    e_phnum = struct.unpack_from("<H", blob, off + 0x38)[0]
    e_shoff = struct.unpack_from("<Q", blob, off + 0x28)[0]
    e_shentsize = struct.unpack_from("<H", blob, off + 0x3a)[0]
    e_shnum = struct.unpack_from("<H", blob, off + 0x3c)[0]
    if e_phentsize < 56 or not 0 < e_phnum <= 128:
        return []
    if e_phoff + e_phnum * e_phentsize > limit:
        return []
    sizes = set()
    load = 0
    for i in range(e_phnum):
        ph = off + e_phoff + i * e_phentsize
        p_offset, = struct.unpack_from("<Q", blob, ph + 0x08)
        p_filesz, = struct.unpack_from("<Q", blob, ph + 0x20)
        load = max(load, p_offset + p_filesz)
    if 0 < load <= limit:
        sizes.add(load)
    shdr = e_shoff + e_shnum * e_shentsize
    if 0 < e_shnum < 512 and 0 < shdr <= limit:
        sizes.add(shdr)
    return sorted(sizes, reverse=True)


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__.strip().splitlines()[-1])
    src, dst = sys.argv[1], sys.argv[2]
    with open(src, "rb") as f:
        blob = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
        version, want = expected_digest(blob)
        pos, found = 0, None
        while True:
            pos = blob.find(ELF_MAGIC, pos)
            if pos < 0:
                break
            for size in candidate_sizes(blob, pos):
                image = blob[pos : pos + size]
                if hashlib.sha256(image).hexdigest() == want:
                    found = (pos, size, image)
                    break
            if found:
                break
            pos += 1
        if found is None:
            raise SystemExit(f"embedded opencode-pty {want} not found in {src}")
        off, size, image = found
        with open(dst, "wb") as out:
            out.write(image)
    print(f"opencode-pty {version} sha256 {want[:16]} @ {off} → {size} bytes → {dst}")


if __name__ == "__main__":
    main()
