# sidecar: unix socket (shared volume, VM-local) -> host TCP via host.containers.internal
import socket, os, threading, sys
path, host, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
try: os.unlink(path)
except FileNotFoundError: pass
s = socket.socket(socket.AF_UNIX); s.bind(path); os.chmod(path, 0o600 if False else 0o666); s.listen(8)
def pipe(a, b):
    try:
        while (d := a.recv(65536)): b.sendall(d)
    except OSError: pass
    finally:
        try: b.shutdown(socket.SHUT_WR)
        except OSError: pass
while True:
    c, _ = s.accept(); u = socket.create_connection((host, port))
    threading.Thread(target=pipe, args=(c, u), daemon=True).start(); threading.Thread(target=pipe, args=(u, c), daemon=True).start()
