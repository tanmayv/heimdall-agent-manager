import socket,sys
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR,1)
s.bind((sys.argv[1], int(sys.argv[2]))); s.listen(4); s.settimeout(40)
try:
  while True:
    c,a=s.accept(); print("accepted from",a,flush=True); d=c.recv(100); c.sendall(b"pong:"+d); c.close()
except socket.timeout: print("listener done")
