# Installs the microphone hook by hand (apply.py does it too), or takes it out:
# mic.py <vm>          mic.py <vm> --restore   puts vphone's own plugin back.
import socket,json,sys,os,time
vm=sys.argv[1];restore='--restore' in sys.argv;here=os.path.dirname(os.path.abspath(__file__))
stock=os.environ.get('VPHONE_BUNDLE','/Library/Application Support/vphone-launchpad/Bundles/2.19.0/VPhone.bundle')+'/Contents/Resources/guest-resources/VPhoneVirtIOSound.driver'
guest='/System/Library/Audio/Plug-Ins/HAL/VPhoneVirtIOSound.driver'
def call(o):
    s=socket.socket(socket.AF_UNIX);s.settimeout(120);s.connect(os.path.expanduser('~/.vphone/machines/%s/vphone.sock'%vm));s.sendall((json.dumps(o)+'\n').encode());b=b''
    while not b.endswith(b'\n'):
        c=s.recv(65536)
        if not c:break
        b+=c
    s.close();r=json.loads(b)
    if not r.get('ok'):raise RuntimeError(r.get('error'))
    return r.get('result',{})
def rpc(m,p={}):return call({'t':'rpc','method':m,'params':p})
def put(local,dst,mode):
    tmp='/var/root/Library/Caches/i4mic.tmp'
    call({'t':'push','local':local,'path':tmp,'mode':mode})
    try:rpc('files.remove',{'path':dst})
    except RuntimeError:pass
    rpc('files.copy',{'from':tmp,'to':dst});rpc('files.chmod',{'path':dst,'mode':mode})
src=stock if restore else os.path.join(here,'VPhoneVirtIOSound.driver')
if not restore:put(os.path.join(here,'libi4mic.dylib'),'/usr/lib/libi4mic.dylib','755')
put(src+'/_CodeSignature/CodeResources',guest+'/_CodeSignature/CodeResources','644')
put(src+'/VPhoneVirtIOSound',guest+'/VPhoneVirtIOSound','755')
print('mic: restored' if restore else 'mic: installed','- restart the VM to load it')
