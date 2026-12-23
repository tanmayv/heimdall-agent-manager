# RC1b fault injection: a TCP proxy in front of the local hub. Until the fault
# window ends, a new connection whose first request targets a bridge feed
# (/api/v1/bridge/recall/documents or /task-chain-search/documents) gets 503 and
# is closed; everything else (hello, WebSocket, unlock) is piped through.
# usage: python3 -I feed-fault-proxy.py <listen-port> <hub-port> <window-file> [all|later-pages]
#   window-file holds the epoch seconds the fault ends; logs one line per request.
#   later-pages (review round 1): fail only recall-feed pages after the first
#   (after_revision != 0), so the first pass commits page 1 and then fails.
import socket, sys, threading, time
lp, hp, wf = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
mode = sys.argv[4] if len(sys.argv) > 4 else "all"
def until():
    try: return float(open(wf).read().strip() or 0)
    except Exception: return 0.0
def pipe(a, b):
    try:
        while True:
            d = a.recv(65536)
            if not d: break
            b.sendall(d)
    except Exception: pass
    finally:
        for s in (a, b):
            try: s.shutdown(socket.SHUT_RDWR)
            except Exception: pass
def handle(c):
    first = b""
    c.settimeout(5)
    try:
        while b"\r\n" not in first:
            d = c.recv(4096)
            if not d: c.close(); return
            first += d
    except Exception: c.close(); return
    c.settimeout(None)
    line = first.split(b"\r\n", 1)[0].decode("latin1")
    feed = "/bridge/recall/documents" in line or "/bridge/task-chain-search/documents" in line
    later = "/bridge/recall/documents" in line and "after_revision=0&" not in line and "after_revision=0 " not in line
    now = time.time()
    if feed and now < until() and (mode == "all" or later):
        print(f"{now:.3f} FAIL {line[:110]}", flush=True)
        c.sendall(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); c.close(); return
    if feed: print(f"{now:.3f} PASS {line[:110]}", flush=True)
    u = socket.create_connection(("127.0.0.1", hp)); u.sendall(first)
    threading.Thread(target=pipe, args=(c, u), daemon=True).start()
    threading.Thread(target=pipe, args=(u, c), daemon=True).start()
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", lp)); s.listen(64)
while True:
    c, _ = s.accept(); threading.Thread(target=handle, args=(c,), daemon=True).start()
