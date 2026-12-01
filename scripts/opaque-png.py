#!/usr/bin/env python3
"""Rewrites an RGBA PNG with alpha forced to 255 (pure Python, no PIL).

Starnix framebuffer clients such as Xorg write XRGB pixels with a zero X byte;
Scenic composites the image opaquely, but `ffx target screenshot` keeps the
zero alpha, so viewers show the screenshot as transparent/white.
"""
import struct
import sys
import zlib


def main(src, dst):
    d = open(src, "rb").read()
    i, idat, chunks = 8, b"", []
    while i + 8 <= len(d):
        (n,) = struct.unpack(">I", d[i:i + 4])
        t, c = d[i + 4:i + 8], d[i + 8:i + 8 + n]
        if t == b"IEND":
            # `ffx target screenshot` pads the file with zeros after IEND.
            break
        if t == b"IHDR":
            w, h, bd, ct = struct.unpack(">IIBB", c[:10])
            assert bd == 8 and ct == 6, "expects 8-bit RGBA"
        elif t == b"IDAT":
            idat += c
        i += 12 + n
    raw, bpp, stride = zlib.decompress(idat), 4, w * 4
    out, prev = bytearray(), bytearray(stride)
    for y in range(h):
        f = raw[y * (stride + 1)]
        line = bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        for x in range(stride):
            a = line[x - bpp] if x >= bpp else 0
            b = prev[x]
            c = prev[x - bpp] if x >= bpp else 0
            if f == 1:
                line[x] = (line[x] + a) & 255
            elif f == 2:
                line[x] = (line[x] + b) & 255
            elif f == 3:
                line[x] = (line[x] + (a + b) // 2) & 255
            elif f == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[x] = (line[x] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        prev = bytearray(line)
        line[3::4] = b"\xff" * w
        out += b"\x00" + line

    def chunk(t, c):
        return struct.pack(">I", len(c)) + t + c + struct.pack(">I", zlib.crc32(t + c))

    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(bytes(out), 6)) + chunk(b"IEND", b"")
    open(dst, "wb").write(png)


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
