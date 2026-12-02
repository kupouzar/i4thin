# Puts our SpringBoard layout into a running VM and resprings. Needed after every
# start: vphone restores its own copy of this library when it connects.
import socket,json,sys,os,hashlib,time
vm=sys.argv[1];here=os.path.dirname(os.path.abspath(__file__));names=['libhapticsfix.dylib','libsigninfix.dylib']
sha=lambda p:hashlib.sha256(open(p,'rb').read()).hexdigest()
stock=os.environ.get('VPHONE_BUNDLE','/Library/Application Support/vphone-launchpad/Bundles/2.19.0/VPhone.bundle')+'/Contents/Resources/guest-resources/'
def call(o):
    s=socket.socket(socket.AF_UNIX);s.settimeout(120);s.connect(os.path.expanduser('~/.vphone/machines/%s/vphone.sock'%vm));s.sendall((json.dumps(o)+'\n').encode());b=b''
    while not b.endswith(b'\n'):
        c=s.recv(65536)
        if not c:break
        b+=c
    s.close()
    r=json.loads(b)
    if not r.get('ok'):raise RuntimeError(r.get('error'))
    return r.get('result',{})
def rpc(m,p={}):return call({'t':'rpc','method':m,'params':p})
def guest_hashes():return {l['name']:l['sha256'] for l in rpc('environment.status')['libraries']}
# Wait until vphone has put its own copies back, or it would overwrite ours afterwards.
for i in range(90):
    try:
        now=guest_hashes()
        if all(now.get(n) in (None,sha(stock+n)) for n in names):break
    except (OSError,RuntimeError,ValueError):pass
    time.sleep(1)
else:sys.exit('layout: vphone did not finish its library update')
mine=[n for n in names if now.get(n)]            # only libraries this VM has
for n in mine:call({'t':'push','local':os.path.join(here,n),'path':'/var/root/Library/Caches/vphone-environment/'+n,'mode':'755'})
rpc('environment.install',{'libraries':[{'name':n,'sha256':sha(os.path.join(here,n))} for n in mine]})
# The app-side haptic hook: its own file beside vphone's libraries (the install above left / writable).
if 'libsigninfix.dylib' in mine:
    tmp='/var/root/Library/Caches/i4haptic.tmp';dst='/usr/lib/libi4haptic.dylib'
    call({'t':'push','local':os.path.join(here,'libi4haptic.dylib'),'path':tmp,'mode':'755'})
    rpc('files.remove',{'path':dst})
    rpc('files.copy',{'from':tmp,'to':dst})
    rpc('files.chmod',{'path':dst,'mode':'755'})
# The microphone hook sits in vphone's sound plugin on the system volume: it stays across
# restarts, so it is only written when the guest has something else (see mic.py).
guest='/System/Library/Audio/Plug-Ins/HAL/VPhoneVirtIOSound.driver'
mic=[(os.path.join(here,'libi4mic.dylib'),'/usr/lib/libi4mic.dylib','755'),
     (os.path.join(here,'VPhoneVirtIOSound.driver/_CodeSignature/CodeResources'),guest+'/_CodeSignature/CodeResources','644'),
     (os.path.join(here,'VPhoneVirtIOSound.driver/VPhoneVirtIOSound'),guest+'/VPhoneVirtIOSound','755')]
def differs(local,path):
    got=os.path.join(here,'.guestfile')
    try:call({'t':'pull','path':path,'local':got});return sha(got)!=sha(local)
    except (RuntimeError,OSError):return True
    finally:
        if os.path.exists(got):os.remove(got)
def put(local,dst,mode):
    tmp='/var/root/Library/Caches/i4mic.tmp'
    call({'t':'push','local':local,'path':tmp,'mode':mode})
    try:rpc('files.remove',{'path':dst})
    except RuntimeError:pass
    rpc('files.copy',{'from':tmp,'to':dst});rpc('files.chmod',{'path':dst,'mode':mode})
try:
    if any(differs(l,d) for l,d,_ in mic if not d.endswith('CodeResources')):
        for f in mic:put(*f)
        found,cursor=[],None
        while True:                                  # restart the sound server so that it loads it
            page=rpc('processes.list',{'cursor':cursor} if cursor else {})
            found+=[x['pid'] for x in page['processes'] if x.get('name')=='audiomxd']
            cursor=page.get('next_cursor')
            if not cursor:break
        for pid in found:rpc('processes.kill',{'pid':pid,'force':True})
        print('microphone: installed')
except (RuntimeError,OSError,KeyError) as e:print('microphone: not installed:',e,file=sys.stderr)
rpc('system.respring',{'force':True})
# The camera hook in SpringBoard replaces the frame file; whatever mapped the old one must start again.
try:
    time.sleep(6);found,cursor=[],None
    while True:
        page=rpc('processes.list',{'cursor':cursor} if cursor else {})
        found+=[x['pid'] for x in page['processes'] if x.get('name')=='cameracaptured']
        cursor=page.get('next_cursor')
        if not cursor:break
    for pid in found:rpc('processes.kill',{'pid':pid,'force':True})
except (RuntimeError,OSError,KeyError) as e:print('camera: cameracaptured not restarted:',e,file=sys.stderr)
print('layout: applied')
