import socket,json,sys,os
s=socket.socket(socket.AF_UNIX);s.settimeout(60);s.connect(os.path.expanduser('~/.vphone/machines/%s/vphone.sock'%sys.argv[1]))
s.sendall((sys.argv[2]+'\n').encode());b=b''
while not b.endswith(b'\n'):
    c=s.recv(65536)
    if not c:break
    b+=c
r=json.loads(b);r.pop('image',None);print(json.dumps(r)[:int(sys.argv[3]) if len(sys.argv)>3 else 1500])
