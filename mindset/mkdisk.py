#!/usr/bin/env python3
"""mkdisk.py <boot.bin> <boing.com> <out.img>: a 360 KB FAT12 disk that boots
straight into BOING and also carries BOING.COM for use from DOS."""
import struct
import sys

SECTOR, TOTAL, FAT_SECTORS, ROOT_ENTRIES, CLUSTER = 512, 720, 2, 112, 1024
DATA = 1 + 2 * FAT_SECTORS + ROOT_ENTRIES * 32 // SECTOR

boot, com = (open(p, 'rb').read() for p in sys.argv[1:3])
assert len(boot) == SECTOR and len(com) <= 0xFE00
boot = bytearray(boot)
struct.pack_into('<H', boot, 508, -(-len(com) // SECTOR))

clusters = -(-len(com) // CLUSTER)
chain = [0xFFD, 0xFFF] + list(range(3, clusters + 2)) + [0xFFF]
chain += [0] * (len(chain) % 2)
fat = bytearray()
for a, b in zip(chain[::2], chain[1::2]):
    fat += bytes((a & 0xFF, a >> 8 | (b & 0xF) << 4, b >> 4))
fat = fat.ljust(FAT_SECTORS * SECTOR, b'\0')

date = (1984 - 1980) << 9 | 1 << 5 | 7      # CES, January 1984
root = struct.pack('<11sB10sHHHI', b'BOING   COM', 0x20, b'', 0, date, 2, len(com))

img = bytes(boot) + bytes(fat) * 2 + root.ljust(ROOT_ENTRIES * 32, b'\0') + com
assert DATA * SECTOR + len(com) == len(img)
with open(sys.argv[3], 'wb') as f:
    f.write(img.ljust(TOTAL * SECTOR, b'\0'))
print(f'{sys.argv[3]}: BOING.COM {len(com)} bytes')
