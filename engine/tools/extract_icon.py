#!/usr/bin/env python3
"""Save the game's own 256 px icon (from the .exe resources) as a PNG.  usage: extract_icon.py <exe> <out.png>"""
import struct
import sys


def main(exe, out):
    d = open(exe, 'rb').read()
    pe = struct.unpack_from('<I', d, 0x3c)[0]
    nsec = struct.unpack_from('<H', d, pe + 6)[0]
    optsz = struct.unpack_from('<H', d, pe + 20)[0]
    secs = [struct.unpack_from('<8sIIII', d, pe + 24 + optsz + 40 * i) for i in range(nsec)]

    def r2f(rva):
        for _, vs, va, rs, ra in secs:
            if va <= rva < va + max(vs, rs):
                return rva - va + ra
        raise ValueError(hex(rva))

    base = r2f(struct.unpack_from('<I', d, pe + 24 + 96 + 8 * 2)[0])

    def entries(off):
        nn, ni = struct.unpack_from('<HH', d, base + off + 12)
        return [struct.unpack_from('<II', d, base + off + 16 + 8 * i) for i in range(nn + ni)]

    def leaf(ptr):
        while ptr & 0x80000000:
            ptr = entries(ptr & 0x7fffffff)[0][1]
        rva, size = struct.unpack_from('<II', d, base + ptr)
        return d[r2f(rva):r2f(rva) + size]

    types = dict(entries(0))
    icons = {n: leaf(p) for n, p in entries(types[3] & 0x7fffffff)}
    groups = sorted(entries(types[14] & 0x7fffffff))        # the lowest group id is the main icon
    for _, gp in groups:
        g = leaf(gp)
        for i in range(struct.unpack_from('<H', g, 4)[0]):
            iid = struct.unpack_from('<H', g, 6 + 14 * i + 12)[0]
            im = icons.get(iid, b'')
            if im[:8] == b'\x89PNG\r\n\x1a\n':
                open(out, 'wb').write(im)
                return 0
    print('no PNG icon in', exe, file=sys.stderr)
    return 1


if __name__ == '__main__':
    sys.exit(main(*sys.argv[1:3]))
