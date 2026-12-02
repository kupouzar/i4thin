import socket,json,sys,os,zipfile,struct,uuid,tempfile,re
ipa,vm=sys.argv[1],sys.argv[2]
if not os.path.isfile(ipa): sys.exit('No such file: '+ipa)
def encrypted(b):
    """Is the app binary FairPlay encrypted (cryptid set)?"""
    if b[:4]==b'\xca\xfe\xba\xbe':
        return any(encrypted(b[o:o+s]) for o,s in (struct.unpack('>II',b[16+i*20:24+i*20]) for i in range(struct.unpack('>I',b[4:8])[0])))
    if b[:4] not in (b'\xcf\xfa\xed\xfe',b'\xce\xfa\xed\xfe'): return False
    at=32 if b[:4]==b'\xcf\xfa\xed\xfe' else 28
    for _ in range(struct.unpack('<I',b[16:20])[0]):
        cmd,size=struct.unpack('<II',b[at:at+8])
        if cmd in (0x21,0x2c): return struct.unpack('<I',b[at+16:at+20])[0]!=0
        at+=size
    return False
try:
    with zipfile.ZipFile(ipa) as z:
        import plistlib
        info=next(n for n in z.namelist() if n.startswith('Payload/') and n.count('/')==2 and n.endswith('.app/Info.plist'))
        p=plistlib.loads(z.read(info))
        if encrypted(z.read(info[:-len('Info.plist')]+p['CFBundleExecutable'])):
            sys.exit('This IPA is still encrypted (an App Store download). It will not run in the virtual iPhone.')
        print('Installing %s (%s)'%(p.get('CFBundleDisplayName') or p.get('CFBundleName'),p.get('CFBundleIdentifier')))
except (zipfile.BadZipFile,StopIteration,KeyError): sys.exit('Not an IPA: no Payload/*.app inside.')
# An Apple Watch companion app is of no use here, and its 32-bit watch code stops vphone's
# signer ("slice ... is not 64-bit little-endian"): install a copy without it.
watch=re.compile(r'Payload/[^/]+\.app/(Watch|com\.apple\.WatchPlaceholder)/')
with zipfile.ZipFile(ipa) as z:
    if any(watch.match(n) for n in z.namelist()):
        work=tempfile.TemporaryDirectory()
        slim=os.path.join(work.name,'app.ipa')
        with zipfile.ZipFile(slim,'w',zipfile.ZIP_DEFLATED,compresslevel=1) as out:
            for i in z.infolist():
                if not watch.match(i.filename):out.writestr(i,z.read(i),compress_type=zipfile.ZIP_DEFLATED)
        print('Leaving out the Apple Watch app.')
        ipa=slim
sock=os.path.expanduser('~/.vphone/machines/%s/vphone.sock'%vm)
def call(o):
    s=socket.socket(socket.AF_UNIX);s.settimeout(900)
    try: s.connect(sock)
    except OSError: sys.exit('The virtual iPhone "%s" is not running. Start it with bridge/run.sh first.'%vm)
    s.sendall((json.dumps(o)+'\n').encode());b=b''
    while not b.endswith(b'\n'):
        c=s.recv(65536)
        if not c: break
        b+=c
    r=json.loads(b)
    if not r.get('ok'): sys.exit('Failed: %s'%r.get('error'))
    return r.get('result',{})
guest='/var/mobile/Documents/vphone-installs/%s.ipa'%uuid.uuid4()
try: call({'t':'push','local':ipa,'path':guest})
except SystemExit:
    call({'t':'rpc','method':'files.mkdir','params':{'path':os.path.dirname(guest)}});call({'t':'push','local':ipa,'path':guest})
r=call({'t':'rpc','method':'apps.install','params':{'path':guest,'registration':'User'}})
print('Installed:',r.get('bundle_id'))
