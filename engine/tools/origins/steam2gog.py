#!/usr/bin/env python3
"""Turn the Steam BatmanOrigins.exe (build 0x53597942) into the same file the GOG release ships:
drop the SteamStub '.bind' section (the game code is not encrypted), restore the original entry point,
apply GOG's offline patches and import the Steam API from common.dll instead of steam_api.dll."""
import hashlib, struct, sys
src, dst = sys.argv[1], sys.argv[2]
d = bytearray(open(src, 'rb').read())
STEAM_MD5 = '8f046eceb7e5'
assert hashlib.md5(d).hexdigest().startswith(STEAM_MD5), 'unknown Steam build'
pe = struct.unpack_from('<I', d, 0x3c)[0]
so = pe + 0x18 + struct.unpack_from('<H', d, pe + 0x14)[0]
n = struct.unpack_from('<H', d, pe + 6)[0]
bind = so + 40 * (n - 1)
assert d[bind:bind + 5] == b'.bind'
raw_size, raw_off = struct.unpack_from('<II', d, bind + 16)
struct.pack_into('<H', d, pe + 6, n - 1)                 # NumberOfSections
struct.pack_into('<I', d, pe + 0x28, 0x1213463 - 0x400000)   # original entry point
struct.pack_into('<I', d, pe + 0x50, 0x32eb000 - 0x400000)   # SizeOfImage without .bind
d[bind:bind + 40] = bytes(40)
del d[raw_off:raw_off + raw_size]                        # keep the signature data that follows (as GOG did)
# fields the stub tool changes; GOG's file has the linker's originals
for i in range(n - 1):                                    # page-rounded VirtualSize, as in GOG's file
    o = so + 40 * i + 8
    struct.pack_into('<I', d, o, (struct.unpack_from('<I', d, o)[0] + 0xfff) & ~0xfff)
def patch(va, old, new):
    off = va - 0x401000 + 0x400
    assert bytes(d[off:off + len(old)]) == old, hex(va)
    d[off:off + len(new)] = new
patch(0x5de530, bytes.fromhex('e82bdeffff'), bytes.fromhex('9090909090'))   # skip online subsystem start
patch(0xbfd1d6, bytes.fromhex('0f8e7c'), bytes.fromhex('e97d00'))           # offline: skip online login checks
patch(0xbfd25f, bytes.fromhex('0f840901'), bytes.fromhex('e90a0100'))
patch(0xbfd34a, bytes.fromhex('74'), bytes.fromhex('eb'))
patch(0xd528cf, bytes.fromhex('0f855501'), bytes.fromhex('e9560100'))
name = 0x13b7ba4
assert d[name:name + 14] == b'steam_api.dll\0'
d[name:name + 14] = b'common.dll\0\0\0\0'
GOG_MD5 = 'c10a8dbf4109ea7abed4e815f26dbabb'   # the translated exe: anything else would run with mismatched code
got = hashlib.md5(d).hexdigest()
assert got == GOG_MD5, 'conversion produced %s, expected the GOG exe %s' % (got, GOG_MD5)
open(dst, 'wb').write(d)
print(dst, got)
