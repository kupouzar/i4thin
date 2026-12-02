# A small app store for the virtual iPhone, served by the Mac on the VM network only.
#   store.py <vm> [port]
# Apps come from store/apps/*.ipa (a text file of the same name is its description) and from
# the AltStore-style sources listed, one https address a line, in store/sources.txt.
# Only unencrypted apps install. The VM can ask for the list, an icon, and to install an app
# that is on the list; and search the App Store and have the Mac download a search result with
# ipatool (appstore.py: saved encrypted in downloads/, never installed from there). No paths,
# no addresses, no commands; the Apple ID stays with ipatool on the Mac.
import hashlib,html,http.server,json,os,plistlib,re,secrets,socket,socketserver,subprocess,sys,tempfile,threading,time,urllib.parse,urllib.request,zipfile
here=os.path.dirname(os.path.abspath(__file__));sys.path.append(here)
import appstore
downloads_left=[10]                       # per run: anything in the VM could ask, so not without end
vm=sys.argv[1];port=int(sys.argv[2]) if len(sys.argv)>2 else 8104
HOST='192.168.64.1'                       # the Mac as the VM sees it; never Wi-Fi
token=secrets.token_urlsafe(24)           # in the page only: other web pages cannot ask for installs
installer=os.path.join(here,'..','tools','install_ipa.py')
catalog,icons={},{}                       # id -> app, id -> png of a local app
status={};busy=threading.Lock();cache={}

def key(*parts):return hashlib.sha256('\0'.join(parts).encode()).hexdigest()[:16]
def read_ipa(path):
    with zipfile.ZipFile(path) as z:
        names=z.namelist()
        info=next(n for n in names if re.fullmatch(r'Payload/[^/]+\.app/Info\.plist',n))
        p=plistlib.loads(z.read(info));root=info[:-len('Info.plist')]
        wanted=[]
        for k in ('CFBundleIcons','CFBundleIcons~ipad'):
            wanted+=p.get(k,{}).get('CFBundlePrimaryIcon',{}).get('CFBundleIconFiles',[])
        wanted+=p.get('CFBundleIconFiles',[])
        found=[n for n in names if n.startswith(root) and n.endswith('.png') and '/' not in n[len(root):]
               and any(n[len(root):].startswith(w.removesuffix('.png') if hasattr(str,'removesuffix') else re.sub(r'\.png$','',w)) for w in wanted)]
        icon=max(found,key=lambda n:z.getinfo(n).file_size) if found else None
        return p,(z.read(icon) if icon and z.getinfo(icon).file_size<2<<20 else None)
def local_apps():
    folder=os.path.join(here,'apps')
    for f in sorted(os.listdir(folder)):
        if not f.lower().endswith(('.ipa','.tipa')):continue
        path=os.path.join(folder,f)
        try:
            stamp=(path,os.path.getmtime(path),os.path.getsize(path))
            if stamp not in cache:cache[stamp]=read_ipa(path)
            p,png=cache[stamp]
        except (OSError,zipfile.BadZipFile,StopIteration,ValueError):continue
        note=os.path.splitext(path)[0]+'.txt'
        about=open(note,errors='replace').read(4000) if os.path.isfile(note) else '%s, needs iOS %s'%(p.get('CFBundleIdentifier'),p.get('MinimumOSVersion','?'))
        i=key('file',f)
        if png:icons[i]=png
        yield i,dict(name=p.get('CFBundleDisplayName') or p.get('CFBundleName') or f,version=str(p.get('CFBundleShortVersionString','')),
                     by='On this Mac',about=about,icon='/icon/'+i if png else '',path=path)
def parse_source(d):
    for a in d.get('apps',[]):
        v=(a.get('versions') or [a])[0]
        url,bundle=str(v.get('downloadURL','')),str(a.get('bundleIdentifier',''))
        if not url.startswith('https://') or not bundle:continue
        host=(urllib.parse.urlparse(url).hostname or '')
        if host=='patreon.com' or host.endswith('.patreon.com'):continue     # needs a sign-in: cannot be fetched
        icon=str(a.get('iconURL',''))
        yield key('web',url,bundle),dict(name=str(a.get('name',bundle)),version=str(v.get('version','')),
            by=str(a.get('developerName') or d.get('name','')),about=str(a.get('localizedDescription',''))[:4000],
            icon=icon if icon.startswith('https://') else '',url=url,source=str(d.get('name') or 'Source'))
def fetch(url,timeout):                   # some hosts refuse Python's own User-Agent
    return urllib.request.urlopen(urllib.request.Request(url,headers={'User-Agent':'VStore/1.0'}),timeout=timeout)
def sources():
    try:lines=open(os.path.join(here,'sources.txt')).read().split()
    except OSError:return
    for u in lines:
        if not u.startswith('https://'):continue
        if u not in cache or time.time()-cache[u][0]>600:
            try:
                with fetch(u,15) as r:cache[u]=(time.time(),list(parse_source(json.loads(r.read(8<<20)))))
            except Exception as e:print('[store] source failed:',u,e,flush=True);cache[u]=(time.time(),[])
        yield from cache[u][1]
def refresh():
    fresh=dict(local_apps());fresh.update(sources())
    catalog.clear();catalog.update(fresh)

def install(i,app):
    try:
        with tempfile.TemporaryDirectory() as work:
            path=app.get('path')
            if not path:
                status[i]='Downloading';path=os.path.join(work,'app.ipa');got=0
                with fetch(app['url'],60) as r,open(path,'wb') as out:
                    if not r.geturl().startswith('https://'):raise RuntimeError('the download left https')
                    while True:
                        block=r.read(1<<20)
                        if not block:break
                        got+=len(block)
                        if got>4<<30:raise RuntimeError('over 4 GB')
                        out.write(block)
            status[i]='Installing'
            r=subprocess.run([sys.executable,'-I',installer,path,vm],capture_output=True,text=True,timeout=1200)
            status[i]='Installed' if r.returncode==0 else (r.stderr.strip() or r.stdout.strip() or 'Failed')[-300:]
    except Exception as e:status[i]='Failed: %s'%e
    finally:busy.release();print('[store]',app['name'],status[i],flush=True)

PAGE='''<!doctype html><meta charset="utf-8"><title>V Store</title>
<link rel="apple-touch-icon" href="/apple-touch-icon.png">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="apple-mobile-web-app-capable" content="yes"><meta name="apple-mobile-web-app-title" content="V Store">
<style>
:root{color-scheme:light dark;-webkit-text-size-adjust:100%}*{box-sizing:border-box}
body{font:14px/1.3 -apple-system;margin:0;padding:0 max(10px,env(safe-area-inset-right)) 16px max(10px,env(safe-area-inset-left));overflow-x:hidden;overflow-wrap:anywhere}
h1{font-size:24px;margin:8px 0 6px}h2{font-size:18px;margin:16px 0 4px}
.a{display:flex;gap:8px;padding:8px 0;border-top:1px solid #8884;align-items:flex-start}
img,.n{width:44px;height:44px;border-radius:10px;background:#8883;flex:none}.t{flex:1;min-width:0}b{display:block;font-size:15px}
.s{color:#888;font-size:11px}.d{font-size:12px;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;white-space:pre-line}
.d.open{display:block}
button{flex:none;border:0;border-radius:14px;min-height:28px;padding:4px 10px;font:600 13px -apple-system;background:#8883;color:#07f}
form{display:flex;gap:6px;margin:8px 0}
.tick{color:#34c759;font-weight:700;font-size:15px}progress{display:block;width:100%;height:6px;margin-top:3px}
/* 16px and over: Safari zooms the whole page into a smaller text field */
input{font:16px -apple-system;min-width:0;height:34px;border:0;border-radius:10px;padding:0 8px;background:#8882;color:inherit}
#q{flex:1}#c{width:40px;text-align:center;padding:0}
section[hidden]{display:none!important}
body{padding-bottom:calc(60px + env(safe-area-inset-bottom))}
nav{position:fixed;left:0;right:0;bottom:0;display:flex;background:Canvas;border-top:1px solid #8884;padding-bottom:env(safe-area-inset-bottom)}
nav button{flex:1;background:none;border-radius:0;color:#888;font-size:10px;height:46px;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:2px}
nav button[aria-current]{color:#07f}nav svg{width:22px;height:22px;fill:none;stroke:currentColor;stroke-width:1.8;stroke-linejoin:round;stroke-linecap:round}
/* landscape, 480 wide: two columns */
h3{font-size:13px;color:#888;margin:14px 0 2px;grid-column:1/-1}
@media(orientation:landscape){#list,#found,#remote{display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1fr);column-gap:12px;align-content:start}h1{margin-top:4px;font-size:20px}}
</style>
<section id="local"><h1>V Store</h1><div id="note" class="s" hidden></div><div id="list">Loading</div></section>
<section id="sources" hidden><h1>Sources</h1><div id="remote">Loading</div></section>
<section id="search" hidden><h1>App Store</h1><div class="s">Downloads go to the Mac, encrypted. They cannot be installed here.</div>
<form id="f"><input id="q" type="search" placeholder="Search"><input id="c" maxlength="2" autocapitalize="off" aria-label="Store country"><button>Go</button></form><div id="found"></div></section>
<nav><button data-tab="local" aria-current="page"><svg viewBox="0 0 24 24"><path d="M4 4h7v7H4zM13 4h7v7h-7zM4 13h7v7H4zM13 13h7v7h-7z"/></svg>Library</button>
<button data-tab="sources"><svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3c3 3 3 15 0 18M12 3c-3 3-3 15 0 18"/></svg>Sources</button>
<button data-tab="search"><svg viewBox="0 0 24 24"><circle cx="10.5" cy="10.5" r="6.5"/><path d="M15.5 15.5 21 21"/></svg>Search</button></nav><script>
for(const t of document.querySelectorAll('nav button'))t.onclick=()=>{for(const o of document.querySelectorAll('nav button')){
 o.toggleAttribute('aria-current',o===t);document.getElementById(o.dataset.tab).hidden=o!==t}scrollTo(0,0);if(t.dataset.tab!=='search')load()}
const T=%TOKEN%,list=document.getElementById('list')
function el(t,c,x){const e=document.createElement(t);if(c)e.className=c;if(x!=null)e.textContent=x;return e}
// The list looks after itself: asked again every few seconds while the page is in view.
let seen=null,shown='',installing=0,asking=false
const fresh=new Set()
async function load(){if(asking||installing)return;asking=true;let apps
 try{const r=await fetch('/apps',{headers:{'X-Store':T}});if(r.status===403)return location.reload()     // the Mac's server restarted
  apps=await r.json()}catch(e){return}finally{asking=false}
 const now=apps.map(a=>a.id+a.version+a.name+a.about);if(now.join()===shown)return;shown=now.join()
 if(seen){const added=apps.filter(a=>!seen.has(a.id));added.forEach(a=>fresh.add(a.id))
  if(added.length){const n=document.getElementById('note');n.textContent='New: '+added.map(a=>a.name).join(', ');n.hidden=false;setTimeout(()=>n.hidden=true,8000)}}
 seen=new Set(apps.map(a=>a.id));const list=document.getElementById('list'),remote=document.getElementById('remote');list.textContent='';remote.textContent=''
 if(!apps.some(a=>!a.source))list.textContent='No apps yet. Put an IPA in i4thin/store/apps on the Mac.'
 if(!apps.some(a=>a.source))remote.textContent='No source apps. Add a source address to i4thin/store/sources.txt on the Mac.'
 let heading=''
 for(const a of apps){
  if(a.source&&a.source!==heading){heading=a.source;remote.append(el('h3','',heading))}const row=el('div','a'),i=el(a.icon?'img':'div',a.icon?'':'n');if(a.icon)i.src=a.icon
  const t=el('div','t'),d=el('div','d',a.about),s=el('div','s',a.status||'');d.onclick=()=>d.classList.toggle('open')
  t.append(el('b','',a.name),el('div','s',[fresh.has(a.id)?'NEW':'',a.by,a.version].filter(Boolean).join(' - ')),d,s)
  const b=el('button','',a.status==='Installed'?'Again':'Get')
  b.onclick=async()=>{b.disabled=true;installing++;const r=await fetch('/install/'+a.id,{method:'POST',headers:{'X-Store':T}});s.textContent=await r.text()
   const w=setInterval(async()=>{const v=await (await fetch('/status/'+a.id,{headers:{'X-Store':T}})).text();s.textContent=v
    if(v!=='Downloading'&&v!=='Installing'){clearInterval(w);b.disabled=false;installing--}},1000)}
  row.append(i,t,b);(a.source?remote:list).append(row)}}
load()
setInterval(()=>{if(!document.hidden)load()},3000)
document.addEventListener('visibilitychange',()=>{if(!document.hidden)load()})
function done(s,v){s.textContent=v;if(v.startsWith('Saved')){const t=el('span','tick','\u2713 ');s.prepend(t)}}
const found=document.getElementById('found'),H={'X-Store':T},c=document.getElementById('c')
c.value='de'
document.getElementById('f').onsubmit=async e=>{e.preventDefault();document.activeElement.blur();found.textContent='Searching'
 const r=await fetch('/search?'+new URLSearchParams({q:document.getElementById('q').value,c:c.value}),{headers:H});if(!r.ok){found.textContent=await r.text();return}
 const apps=await r.json();found.textContent=apps.length?'':'Nothing found'
 for(const a of apps){const row=el('div','a'),i=el('img'),t=el('div','t'),d=el('div','d',a.about),s=el('div','s',a.status),b=el('button','','Download')
  i.src=a.icon;d.onclick=()=>d.classList.toggle('open');t.append(el('b','',a.name),el('div','s',a.by),el('div','s',a.info),d,s)
  b.onclick=async()=>{b.disabled=true;s.textContent=await (await fetch('/download/'+a.id,{method:'POST',headers:H})).text()
   const p=el('progress');p.max=100;s.after(p)
   const w=setInterval(async()=>{const v=await (await fetch('/dstatus/'+a.id,{headers:H})).text();const m=v.match(/(\\d+)%/);if(m)p.value=+m[1]
    if(v.startsWith('Downloading')){s.textContent=v;return}
    clearInterval(w);p.remove();b.disabled=false;done(s,v)},1000)}
  if(a.status.startsWith('Saved'))done(s,a.status)
  row.append(i,t,b);found.append(row)}}
</script>'''

class Handler(http.server.BaseHTTPRequestHandler):
    timeout=30
    def log_message(self,*a):pass
    def reply(self,code,body,kind='text/plain; charset=utf-8'):
        body=body.encode() if isinstance(body,str) else body
        self.send_response(code);self.send_header('Content-Type',kind);self.send_header('Content-Length',str(len(body)))
        self.send_header('Cache-Control','no-store');self.send_header('X-Frame-Options','DENY');self.end_headers();self.wfile.write(body)
    def allowed(self):                    # from the VM network, asking for this address by number
        return self.client_address[0].startswith('192.168.64.') and self.headers.get('Host')=='%s:%d'%(HOST,port)
    def do_GET(self):
        if not self.allowed():return self.reply(403,'no')
        if self.path.split('?')[0]=='/':return self.reply(200,PAGE.replace('%TOKEN%',json.dumps(token)),'text/html; charset=utf-8')
        if self.path.startswith('/apple-touch-icon') or self.path=='/favicon.ico':
            with open(os.path.join(here,'icon.png'),'rb') as f:return self.reply(200,f.read(),'image/png')
        m=re.fullmatch(r'/icon/([0-9a-f]{16})',self.path)
        if m and m[1] in icons:return self.reply(200,icons[m[1]],'image/png')
        if not secrets.compare_digest(self.headers.get('X-Store',''),token):return self.reply(403,'no')
        if self.path=='/apps':
            refresh()
            return self.reply(200,json.dumps([dict(id=i,status=status.get(i,''),**{k:a[k] for k in ('name','version','by','about','icon')},source=a.get('source','')) for i,a in catalog.items()]),'application/json')
        u=urllib.parse.urlparse(self.path)
        if u.path=='/search':
            q=urllib.parse.parse_qs(u.query);term=q.get('q',[''])[0][:100];country=q.get('c',['de'])[0].lower()
            if not term or not re.fullmatch('[a-z]{2}',country):return self.reply(400,'Type something to search for')
            try:return self.reply(200,json.dumps(appstore.search(term,country)),'application/json')
            except Exception as e:return self.reply(502,'Search failed: %s'%e)
        if self.path.startswith('/dstatus/'):return self.reply(200,appstore.progress(self.path[9:]))
        m=re.fullmatch(r'/status/([0-9a-f]{16})',self.path)
        if m:return self.reply(200,status.get(m[1],''))
        self.reply(404,'no')
    def do_POST(self):
        if not self.allowed() or not secrets.compare_digest(self.headers.get('X-Store',''),token):return self.reply(403,'no')
        if self.path.startswith('/download/'):
            b=self.path[10:]
            if b not in appstore.known:return self.reply(404,'Search for it first')
            if downloads_left[0]<=0:return self.reply(429,'Download limit reached: restart the bridge')
            if not appstore.busy.acquire(blocking=False):return self.reply(409,'Another download is running')
            downloads_left[0]-=1;appstore.status[b]='Downloading'
            print('[store] downloading',b,flush=True)
            threading.Thread(target=appstore.download,args=(b,),daemon=True).start()
            return self.reply(200,'Downloading')
        m=re.fullmatch(r'/install/([0-9a-f]{16})',self.path)
        app=catalog.get(m[1]) if m else None
        if not app:return self.reply(404,'Not on the list')
        if not busy.acquire(blocking=False):return self.reply(409,'Another install is running')
        status[m[1]]='Installing' if app.get('path') else 'Downloading'
        threading.Thread(target=install,args=(m[1],app),daemon=True).start()
        self.reply(200,status[m[1]])

class Server(socketserver.ThreadingMixIn,http.server.HTTPServer):daemon_threads=True
if __name__=='__main__':
    while True:                           # the address appears with the VM
        try:server=Server((HOST,port),Handler);break
        except OSError:time.sleep(2)
    print('[store] in the virtual iPhone open http://%s:%d'%(HOST,port),flush=True)
    server.serve_forever()
