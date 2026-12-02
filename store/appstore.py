# A page on the Mac, for the Mac only, to search the App Store and download apps with ipatool
# under your own Apple ID:   python3 -I store/appstore.py     (sign in first: ipatool auth login)
# Downloads are saved as Apple sends them, encrypted, in store/downloads. They do not run in
# the virtual iPhone, and the store page served to it (store.py) does not look in that folder.
# The Apple ID stays with ipatool; the virtual iPhone cannot reach this server (loopback only).
import http.server,json,os,re,secrets,shutil,socketserver,subprocess,threading,time,urllib.parse,urllib.request,webbrowser
here=os.path.dirname(os.path.abspath(__file__));folder=os.path.join(here,'downloads')
PORT=8105;token=secrets.token_urlsafe(24);status={};known={};busy=threading.Lock();started={}
ipatool=shutil.which('ipatool') or '/opt/homebrew/bin/ipatool'

def search(term,country):
    q=urllib.parse.urlencode(dict(term=term,country=country,entity='software',limit=25))
    with urllib.request.urlopen('https://itunes.apple.com/search?'+q,timeout=15) as r:found=json.loads(r.read(8<<20))
    out=[]
    for a in found.get('results',[]):
        b=a.get('bundleId','')
        if not re.fullmatch(r'[A-Za-z0-9._-]+',b):continue
        try:size=int(a.get('fileSizeBytes',0))
        except ValueError:size=0
        known[b]=dict(free=a.get('price',1)==0,size=size)
        out.append(dict(id=b,name=a.get('trackName',b),by=a.get('sellerName',''),icon=a.get('artworkUrl100',''),about=a.get('description','')[:4000],
            info='%s - %s - needs iOS %s'%(a.get('formattedPrice',''),a.get('version',''),a.get('minimumOsVersion','?')),status=status.get(b,'')))
    return out
def progress(b):
    """The status, with how far a running download is: ipatool's file as it grows."""
    s=status.get(b,'')
    if s!='Downloading':return s
    got=0
    try:
        for f in os.listdir(folder):
            if f.startswith(b+'.ipa'):
                st=os.stat(os.path.join(folder,f))
                if st.st_mtime>=started.get(b,0)-1:got=max(got,st.st_size)
    except OSError:pass
    total=known.get(b,{}).get('size',0)
    if not got:return 'Downloading'
    return 'Downloading %d%% (%d MB)'%(min(99,got*100//total),got>>20) if total else 'Downloading %d MB'%(got>>20)
def backup(path):
    """Copy a finished download to the folder named in backup.txt, if there is one. Only the Mac sets it."""
    try:where=open(os.path.join(here,'backup.txt')).read().strip()
    except OSError:return ''
    if not where or where.startswith('#'):return ''
    where=os.path.realpath(os.path.expanduser(where))
    if where.startswith(os.path.realpath(here)+os.sep) or not os.path.isdir(where):
        print('[store] backup: not a usable folder:',where,flush=True);return ', backup folder not usable'
    name=time.strftime('%Y%m%d-%H%M%S-')+os.path.basename(path)
    shutil.copy2(path,os.path.join(where,name+'.part'));os.rename(os.path.join(where,name+'.part'),os.path.join(where,name))
    print('[store] backed up to',os.path.join(where,name),flush=True)
    return ', backed up'
def download(b):
    started[b]=time.time()
    try:
        os.makedirs(folder,exist_ok=True)
        cmd=[ipatool,'download','--bundle-identifier',b,'--output',os.path.join(folder,b+'.ipa'),'--non-interactive','--format','json']
        if known[b]['free']:cmd.append('--purchase')          # a free app is added to the account, as "Get" does
        r=subprocess.run(cmd,capture_output=True,text=True,timeout=3600,stdin=subprocess.DEVNULL)
        if r.returncode:status[b]='Failed: '+(r.stderr or r.stdout).strip()[-300:]
        else:status[b]='Saved to the Mac (encrypted, not installable here)'+backup(os.path.join(folder,b+'.ipa'))
    except Exception as e:status[b]='Failed: %s'%e
    finally:busy.release()

PAGE='''<!doctype html><meta charset="utf-8"><title>App Store downloads</title><meta name="viewport" content="width=device-width,initial-scale=1">
<style>:root{color-scheme:light dark}body{font:15px -apple-system;max-width:640px;margin:24px auto;padding:0 12px}input,button{font:inherit}
.a{display:flex;gap:12px;padding:12px 0;border-top:1px solid #8884}img{width:60px;height:60px;border-radius:13px;flex:none}.t{flex:1;min-width:0}
.s{color:#888;font-size:12px}.d{font-size:13px;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;white-space:pre-line;cursor:pointer}
.d.open{display:block}button{align-self:center}</style>
<h2>App Store downloads</h2><p class="s">Files are saved encrypted, as Apple sends them, and will not run in the virtual iPhone.</p>
<form id="f"><input id="q" placeholder="Search" size="30"> <input id="c" size="2" maxlength="2" title="Store country"> <button>Search</button></form><div id="list"></div><script>
const T=%TOKEN%,H={'X-Store':T},$=i=>document.getElementById(i)
$('c').value='de'
function el(t,c,x){const e=document.createElement(t);if(c)e.className=c;if(x!=null)e.textContent=x;return e}
$('f').onsubmit=async e=>{e.preventDefault();const list=$('list');list.textContent='Searching'
 const r=await fetch('/search?'+new URLSearchParams({q:$('q').value,c:$('c').value}),{headers:H});if(!r.ok){list.textContent=await r.text();return}
 const apps=await r.json();list.textContent=apps.length?'':'Nothing found'
 for(const a of apps){const row=el('div','a'),i=el('img'),t=el('div','t'),d=el('div','d',a.about),s=el('div','s',a.status),b=el('button','','Download')
  i.src=a.icon;d.onclick=()=>d.classList.toggle('open');t.append(el('b','',a.name),el('div','s',a.by),el('div','s',a.info),d,s)
  b.onclick=async()=>{b.disabled=true;s.textContent=await (await fetch('/download/'+a.id,{method:'POST',headers:H})).text()
   const w=setInterval(async()=>{const v=await (await fetch('/status/'+a.id,{headers:H})).text();s.textContent=v;if(v!=='Downloading'){clearInterval(w);b.disabled=false}},1000)}
  row.append(i,t,b);list.append(row)}}
</script>'''

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self,*a):pass
    def reply(self,code,body,kind='text/plain; charset=utf-8'):
        body=body.encode();self.send_response(code);self.send_header('Content-Type',kind);self.send_header('Content-Length',str(len(body)))
        self.send_header('Cache-Control','no-store');self.send_header('X-Frame-Options','DENY');self.end_headers();self.wfile.write(body)
    def local(self):return self.headers.get('Host') in ('127.0.0.1:%d'%PORT,'localhost:%d'%PORT)
    def keyed(self):return self.local() and secrets.compare_digest(self.headers.get('X-Store',''),token)
    def do_GET(self):
        if self.path=='/' and self.local():return self.reply(200,PAGE.replace('%TOKEN%',json.dumps(token)),'text/html; charset=utf-8')
        if not self.keyed():return self.reply(403,'no')
        u=urllib.parse.urlparse(self.path);q=urllib.parse.parse_qs(u.query)
        if u.path=='/search':
            term=q.get('q',[''])[0][:100];country=q.get('c',['de'])[0].lower()
            if not term or not re.fullmatch('[a-z]{2}',country):return self.reply(400,'Type something to search for')
            try:return self.reply(200,json.dumps(search(term,country)),'application/json')
            except Exception as e:return self.reply(502,'Search failed: %s'%e)
        if u.path.startswith('/status/'):return self.reply(200,progress(u.path[8:]))
        self.reply(404,'no')
    def do_POST(self):
        if not self.keyed():return self.reply(403,'no')
        b=self.path[len('/download/'):]
        if not self.path.startswith('/download/') or b not in known:return self.reply(404,'Search for it first')
        if not busy.acquire(blocking=False):return self.reply(409,'Another download is running')
        status[b]='Downloading';threading.Thread(target=download,args=(b,),daemon=True).start();self.reply(200,'Downloading')

class Server(socketserver.ThreadingMixIn,http.server.HTTPServer):daemon_threads=True
if __name__=='__main__':
    server=Server(('127.0.0.1',PORT),Handler)
    print('Open http://127.0.0.1:%d   (Ctrl+C to stop)'%PORT,flush=True)
    if '--no-open' not in os.sys.argv:webbrowser.open('http://127.0.0.1:%d'%PORT)
    server.serve_forever()
