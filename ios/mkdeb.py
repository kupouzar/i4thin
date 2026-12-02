# Packs build/Payload/i4thin.app as a .deb that installs into /Applications (no dpkg needed on the Mac).
import tarfile,io,os,sys
app='build/Payload/i4thin.app'
def tgz(fill):
    b=io.BytesIO()
    with tarfile.open(fileobj=b,mode='w:gz',format=tarfile.GNU_FORMAT) as t: fill(t)
    return b.getvalue()
def root(i): i.uid=i.gid=0;i.uname='root';i.gname='wheel';return i
def text(t,name,s,mode):
    i=root(tarfile.TarInfo(name));i.size=len(s.encode());i.mode=mode;t.addfile(i,io.BytesIO(s.encode()))
def control(t):
    text(t,'./control','Package: local.i4thin\nName: i4thin\nVersion: 0.64\nArchitecture: iphoneos-arm\nSection: Utilities\nDepends: mobilesubstrate\nMaintainer: local\nDescription: Thin client for the virtual iPhone\n',0o644)
    # Respring only on a first install or a removal, to load or drop the Home button add-on. On an upgrade a
    # late respring would hit while the app is already in use (uicache takes a while on this phone).
    text(t,'./postinst','#!/bin/sh\nsu mobile -c /usr/bin/uicache\n{ [ -z "$2" ] || dpkg --compare-versions "$2" lt 0.63; } && { killall AccessibilityUIServer 2>/dev/null; killall SpringBoard; }\nexit 0\n',0o755)
    text(t,'./postrm','#!/bin/sh\nif [ "$1" = remove ]; then su mobile -c /usr/bin/uicache; killall SpringBoard; fi\nexit 0\n',0o755)
def data(t):
    for d in ('./Applications',):
        i=root(tarfile.TarInfo(d));i.type=tarfile.DIRTYPE;i.mode=0o755;t.addfile(i)
    t.add(app,arcname='./Applications/i4thin.app',filter=root)
    for d in ('./Library','./Library/MobileSubstrate','./Library/MobileSubstrate/DynamicLibraries'):
        i=root(tarfile.TarInfo(d));i.type=tarfile.DIRTYPE;i.mode=0o755;t.addfile(i)
    for f,src in (('i4thinhome.dylib','build/i4thinhome.dylib'),('i4thinhome.plist','tweak/i4thinhome.plist')):
        t.add(src,arcname='./Library/MobileSubstrate/DynamicLibraries/'+f,filter=root)
out=b'!<arch>\n'
for name,body in (('debian-binary',b'2.0\n'),('control.tar.gz',tgz(control)),('data.tar.gz',tgz(data))):
    out+=('%-16s%-12d%-6d%-6d%-8s%-10d`\n'%(name,0,0,0,'100644',len(body))).encode()+body+(b'\n' if len(body)%2 else b'')
open('build/i4thin.deb','wb').write(out)
