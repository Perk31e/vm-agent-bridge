#!/usr/bin/env python3
"""Convert a plain qcow2 image (no backing file, no encryption, zlib) to a sparse raw file."""
import struct, sys, zlib
src, dst, size_gib = sys.argv[1], sys.argv[2], int(sys.argv[3])
f = open(src, "rb")
h = f.read(112)
magic, ver, backing, _, cbits, size, crypt, l1n, l1off = struct.unpack(">4sIQIIQIIQ", h[:48])
if magic != b"QFI\xfb" or ver not in (2, 3) or backing or crypt:
    sys.exit("unsupported qcow2 image")
if ver == 3 and struct.unpack(">Q", h[72:80])[0]:
    sys.exit("unsupported incompatible features")
cs = 1 << cbits
want = size_gib << 30
if want < size:
    sys.exit("target smaller than the image: %d bytes" % size)
f.seek(l1off)
l1 = struct.unpack(">%dQ" % l1n, f.read(8 * l1n))
MASK = 0x00FFFFFFFFFFFE00
shift = 62 - (cbits - 8)
with open(dst, "wb") as out:
    out.truncate(want)
    for i, e in enumerate(l1):
        if not e & MASK:
            continue
        f.seek(e & MASK)
        l2 = struct.unpack(">%dQ" % (cs // 8), f.read(cs))
        for j, d in enumerate(l2):
            pos = (i * (cs // 8) + j) * cs
            if pos >= size:
                break
            if d >> 62 & 1:
                off = d & ((1 << shift) - 1)
                n = ((d >> shift) & ((1 << (62 - shift)) - 1)) + 1
                f.seek(off)
                data = zlib.decompressobj(-15).decompress(f.read(n * 512 - (off & 511)), cs)
            elif d & 1 and ver == 3 or not d & MASK:
                continue
            else:
                f.seek(d & MASK)
                data = f.read(cs)
            if data.strip(b"\0"):
                out.seek(pos)
                out.write(data[:size - pos])
print("ok: %d bytes, image %d bytes" % (want, size))
