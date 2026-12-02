# Acts as the iPhone app against i4bridge: apptest.py port keyfile seconds
import socket,struct,sys,time
s=socket.create_connection(('127.0.0.1',int(sys.argv[1])));s.settimeout(5);f=s.makefile('rb')
s.sendall(('k %s\n'%open(sys.argv[2]).read().strip()).encode())
t=time.time();n=0;keys=0;total=0
s.sendall(b't d 0.5 0.5\nt u 0.5 0.5\n')
while time.time()-t<float(sys.argv[3]):
    h=f.read(5)
    if len(h)<5: print('closed');break
    l,ty=struct.unpack('>IB',h);d=f.read(l-1)
    if ty==1: print('avcC profile_idc',d[1],'level',d[3])
    else:
        n+=1;keys+=d[0];total+=len(d);s.sendall(b'a\n')
        if n==20: s.sendall(b'i\n')
print('frames',n,'keys',keys,'fps %.1f'%(n/(time.time()-t)),'avg KB %.1f'%(total/max(n,1)/1000))
