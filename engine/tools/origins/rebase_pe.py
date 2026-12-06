#!/usr/bin/env python3
"""Assign fixed guest bases to the recompiled Arkham Origins modules and write rebased copies.

Static recompilation bakes absolute guest addresses into the generated C, so every module is analysed
in Ghidra *at the address the host will map it*. The host's guest heap owns 0x40000000-0xF0000000 and the
EXE ends at 0x032EB000, so the DLLs (PhysX/APEX prefer 0x10000000, msvcr100 0x78AA0000) are packed from
0x10000000 upward (64 KB aligned); this tool applies their base relocations and records the map.

usage: rebase_pe.py <Binaries/Win32 dir> <out dir>
writes <out>/modules.json and <out>/rebased/<module> (EXE and modules already at their base are copied)."""
import hashlib, json, os, shutil, struct, sys

DLL_REGION = (0x10000000, 0x40000000)   # below gheap.c HEAP_LO
# Load order = dependency order (a module's imports are mapped before it).
MODULES = [
    ('Microsoft.VC100.CRT/msvcr100.dll', 'pack'),
    ('PhysXLoader.dll', 'pack'),
    ('PhysXCore.dll', 'pack'),
    ('PhysXCooking.dll', 'pack'),
    ('PhysXDevice.dll', 'pack'),
    ('NxCharacter.dll', 'pack'),
    ('PhysXExtensions.dll', 'pack'),
    ('ApexFrameworkCHECKED_x86.dll', 'pack'),
    ('APEX_Framework_Legacy_x86.dll', 'pack'),
    ('APEX_LegacyCHECKED_x86.dll', 'pack'),
    ('APEX_ClothingCHECKED_x86.dll', 'pack'),
    ('APEX_DestructibleCHECKED_x86.dll', 'pack'),
    ('APEX_ParticlesCHECKED_x86.dll', 'pack'),
    ('APEX_TurbulenceFSCHECKED_x86.dll', 'pack'),
    ('common.dll', 'pack'),            # GOG's Steam API on Galaxy (appended: keeps earlier slots)
    ('GFSDK_SSAO.win32.dll', 'pack'),      # NVIDIA HBAO+ (DX11 Enhanced ambient occlusion)
    ('GFSDK_ShadowLib.win32.dll', 'pack'), # NVIDIA ShadowLib (DX11 Enhanced shadows)
    ('BatmanOrigins.exe', 'keep'),
]

# Modules a supported install may lack, with the size their slot keeps: Steam has no common.dll (the Steam API then
# comes from the host, steam_origins.c).
OPTIONAL = {'common.dll': 0x69000}

def hdr(d):
    pe = struct.unpack_from('<I', d, 0x3C)[0]
    assert d[pe:pe + 4] == b'PE\0\0' and struct.unpack_from('<H', d, pe + 4)[0] == 0x14C, 'not a PE32 i386 image'
    o = pe + 24
    nsec = struct.unpack_from('<H', d, pe + 6)[0]
    optsz = struct.unpack_from('<H', d, pe + 20)[0]
    secs = []
    for i in range(nsec):
        so = o + optsz + 40 * i
        _, vs, va, rs, ra = struct.unpack_from('<8sIIII', d, so)
        secs.append((va, max(vs, rs), ra))
    return dict(opt=o, base=struct.unpack_from('<I', d, o + 28)[0], size=struct.unpack_from('<I', d, o + 56)[0],
                reloc=struct.unpack_from('<II', d, o + 96 + 5 * 8), secs=secs)

def rva2off(h, rva):
    for va, sz, ra in h['secs']:
        if va <= rva < va + sz:
            return rva - va + ra
    raise ValueError('rva %#x not in a section' % rva)

def rebase(d, new_base):
    d = bytearray(d)
    h = hdr(d)
    delta = (new_base - h['base']) & 0xFFFFFFFF
    rva, size = h['reloc']
    if delta and not rva:
        raise ValueError('module has no relocations; cannot rebase')
    o, end, n = rva2off(h, rva), rva2off(h, rva) + size, 0
    while delta and o < end:
        page, bsz = struct.unpack_from('<II', d, o)
        if bsz < 8:
            break
        for i in range((bsz - 8) // 2):
            e = struct.unpack_from('<H', d, o + 8 + 2 * i)[0]
            typ, off = e >> 12, e & 0xFFF
            if typ == 0:            # IMAGE_REL_BASED_ABSOLUTE (padding)
                continue
            if typ != 3:            # only HIGHLOW exists in i386 images
                raise ValueError('unexpected relocation type %d' % typ)
            p = rva2off(h, page + off)
            struct.pack_into('<I', d, p, (struct.unpack_from('<I', d, p)[0] + delta) & 0xFFFFFFFF)
            n += 1
        o += bsz
    struct.pack_into('<I', d, h['opt'] + 28, new_base)
    return bytes(d), n

def main():
    src, out = sys.argv[1], sys.argv[2]
    os.makedirs(os.path.join(out, 'rebased'), exist_ok=True)
    nxt, mods = DLL_REGION[0], []
    for rel, mode in MODULES:
        if rel in OPTIONAL and not os.path.exists(os.path.join(src, rel)):
            nxt = (nxt + OPTIONAL[rel] + 0xFFFF) & ~0xFFFF     # keep its slot: later modules' addresses are fixed
            print('%-36s (not present; slot kept)' % rel)
            continue
        raw = open(os.path.join(src, rel), 'rb').read()
        h = hdr(raw)
        if mode == 'keep':
            base, data, n = h['base'], raw, 0
        else:
            base = nxt
            data, n = rebase(raw, base)
            nxt = (base + h['size'] + 0xFFFF) & ~0xFFFF
        if mode == 'pack' and nxt > DLL_REGION[1]:
            sys.exit('DLL region overflow at %s' % rel)
        name = os.path.basename(rel)
        open(os.path.join(out, 'rebased', name), 'wb').write(data)
        mods.append(dict(name=name, source=rel, sha256=hashlib.sha256(raw).hexdigest(),
                         rebased_sha256=hashlib.sha256(data).hexdigest(), preferred_base='%#010x' % h['base'],
                         base='%#010x' % base, size='%#x' % h['size'], relocs_applied=n))
        print('%-36s %#010x-%#010x  relocs %6d' % (name, base, base + h['size'], n))
    # overlap check
    spans = sorted((int(m['base'], 16), int(m['base'], 16) + int(m['size'], 16), m['name']) for m in mods)
    for a, b in zip(spans, spans[1:]):
        assert a[1] <= b[0], 'overlap: %s / %s' % (a[2], b[2])
    json.dump(dict(game='origins-gog', modules=mods), open(os.path.join(out, 'modules.json'), 'w'), indent=1)

if __name__ == '__main__':
    main()
