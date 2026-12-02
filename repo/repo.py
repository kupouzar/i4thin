# A Cydia source for updating i4thin over Wi-Fi: repo.py [port]
# Serves the package ios/build.sh last made. The address ends in a random word (kept in
# repo/.token) because the package carries the bridge's key.
import bz2,gzip,hashlib,http.server,io,os,secrets,socket,socketserver,subprocess,sys,tarfile,time
here=os.path.dirname(os.path.abspath(__file__))
deb=os.path.join(here,'..','ios','build','i4thin.deb')
port=int(sys.argv[1]) if len(sys.argv)>1 else 8107
try:token=open(os.path.join(here,'.token')).read().strip()
except OSError:
    token=secrets.token_hex(5)
    with os.fdopen(os.open(os.path.join(here,'.token'),os.O_WRONLY|os.O_CREAT,0o600),'w') as f:f.write(token+'\n')

def members(data):                       # the parts of an ar archive
    at=8
    while at+60<=len(data):
        name=data[at:at+16].decode().strip().rstrip('/');size=int(data[at+48:at+58])
        yield name,data[at+60:at+60+size];at+=60+size+size%2
def packages():
    data=open(deb,'rb').read()
    control=dict(members(data))['control.tar.gz']
    with tarfile.open(fileobj=io.BytesIO(control),mode='r:gz') as t:
        text=t.extractfile('./control').read().decode().strip()
    text+='\nFilename: ./i4thin.deb\nSize: %d\nMD5sum: %s\nSHA1: %s\nSHA256: %s\n'%(
        len(data),hashlib.md5(data).hexdigest(),hashlib.sha1(data).hexdigest(),hashlib.sha256(data).hexdigest())
    return text.encode()+b'\n'
def release():return b'Origin: i4thin\nLabel: i4thin\nSuite: stable\nCodename: ios\nArchitectures: iphoneos-arm\nComponents: main\nDescription: i4thin from your Mac\n'
FILES={'Release':release,'Packages':packages,'Packages.gz':lambda:gzip.compress(packages(),mtime=0),
       'Packages.bz2':lambda:bz2.compress(packages()),'i4thin.deb':lambda:open(deb,'rb').read()}

class Handler(http.server.BaseHTTPRequestHandler):
    timeout=60
    def log_message(self,*a):pass
    def answer(self,body_too):
        parts=self.path.split('?')[0].split('/')
        name=parts[-1];word=parts[1] if len(parts)>2 else ''
        make=FILES.get(name) if secrets.compare_digest(word,token) else None
        try:body=make() if make else None
        except (OSError,KeyError,ValueError):body=None
        if body is None:self.send_response(404);self.send_header('Content-Length','0');self.end_headers();return
        self.send_response(200)
        self.send_header('Content-Type','application/vnd.debian.binary-package' if name=='i4thin.deb' else 'application/octet-stream')
        self.send_header('Content-Length',str(len(body)));self.send_header('Cache-Control','no-store');self.end_headers()
        if body_too:
            self.wfile.write(body)
            if name=='i4thin.deb':print('[repo] the iPhone 4 downloaded the package',flush=True)
    def do_GET(self):self.answer(True)
    def do_HEAD(self):self.answer(False)

class Server(socketserver.ThreadingMixIn,http.server.HTTPServer):daemon_threads=True;allow_reuse_address=True
if __name__=='__main__':
    server=Server(('0.0.0.0',port),Handler)
    host=subprocess.run(['scutil','--get','LocalHostName'],capture_output=True,text=True).stdout.strip() or socket.gethostname()
    print('[repo] Cydia source for updates: http://%s.local:%d/%s/'%(host,port,token),flush=True)
    server.serve_forever()
