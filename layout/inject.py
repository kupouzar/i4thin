# Adds a weak load of another library to a copy of a thin arm64 Mach-O: inject.py in out /path/to/lib
import struct,sys
src,out,dep=sys.argv[1:4];b=bytearray(open(src,'rb').read())
assert b[:4]==b'\xcf\xfa\xed\xfe','thin 64-bit Mach-O expected'
n,size=struct.unpack_from('<II',b,16)
first=len(b);at=32
for _ in range(n):
    cmd,cs=struct.unpack_from('<II',b,at)
    if cmd==0x19:                                   # LC_SEGMENT_64: find the first section's file offset
        for i in range(struct.unpack_from('<I',b,at+64)[0]):
            off=struct.unpack_from('<I',b,at+72+i*80+48)[0]
            if off: first=min(first,off)
    at+=cs
name=dep.encode()+b'\0';cs=(24+len(name)+7)&~7
new=struct.pack('<IIIIII',0x80000018,cs,24,2,0x10000,0x10000)+name+b'\0'*(cs-24-len(name))
assert 32+size+cs<=first,'no room in the header'
b[32+size:32+size+cs]=new;struct.pack_into('<II',b,16,n+1,size+cs)
open(out,'wb').write(b)
