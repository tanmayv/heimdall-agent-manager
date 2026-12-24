#!/bin/bash
# S1 check 2: box with --network none reaching per-instance unix sockets.
# Run on macOS with `podman machine` started. Part B runs entirely inside the
# Podman VM (Linux kernel 7.x, Fedora CoreOS) as the stand-in for a Linux bridge
# host; it is NOT dawnstar.
set -u
PART=${1:-ABC}
IMG=docker.io/library/python:3.12-alpine
BOX_FLAGS="--rm --network none --read-only --cap-drop=all --security-opt no-new-privileges"
CLIENT='import socket;s=socket.socket(socket.AF_UNIX);s.connect("/run/heimdall/agent.sock");s.sendall(b"ping");print("GOT",s.recv(200).decode());print("netdevs:",[l.split(":")[0].strip() for l in open("/proc/net/dev").read().splitlines()[2:]])'
SERVER='import socket,os,struct,sys
p=sys.argv[1]
try: os.unlink(p)
except FileNotFoundError: pass
s=socket.socket(socket.AF_UNIX); s.bind(p); os.chmod(p,0o600); s.listen(4); s.settimeout(40)
c,_=s.accept()
pid,uid,gid=struct.unpack("3i",c.getsockopt(socket.SOL_SOCKET,getattr(socket,"SO_PEERCRED",17),12)) if sys.platform.startswith("linux") else (-1,-1,-1)
d=c.recv(100); c.sendall(("pong:%s peer_pid=%d peer_uid=%d"%(d.decode(),pid,uid)).encode()); c.close()'

if [[ $PART == *A* ]]; then
echo "== A. macOS host socket bind-mounted into a VM container (expected: fails)"
D=$HOME/.cache/s1check2; mkdir -p $D && chmod 700 $D; rm -f $D/agent.sock
python3 -I -c "$SERVER" $D/agent.sock & S=$!; sleep 1
podman run $BOX_FLAGS -v $D:/run/heimdall $IMG python3 -c "$CLIENT" 2>&1 | tail -1
kill $S 2>/dev/null; wait $S 2>/dev/null

fi
if [[ $PART == *B* ]]; then
echo "== B. Linux kernel (inside the Podman VM): host-side listener + direct socket mount"
podman machine ssh -- "set -e; uname -r; D=\$HOME/s1check2; mkdir -p \$D; chmod 700 \$D; rm -f \$D/agent.sock
python3 -I -c '$SERVER' \$D/agent.sock & S=\$!; sleep 1
podman run $BOX_FLAGS --userns=keep-id -v \$D:/run/heimdall:z $IMG python3 -c '$CLIENT'
wait \$S 2>/dev/null; ls -l \$D"

fi
if [[ $PART == *C* ]]; then
echo "== C. macOS fallback: relay sidecar inside the VM (UNAUTHENTICATED byte relay; design only)"
python3 -I -c 'import socket,sys
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(("127.0.0.1",18090)); s.listen(4)
s.settimeout(40); c,a=s.accept(); d=c.recv(100); c.sendall(b"pong-from-host:"+d); c.close()' & T=$!; sleep 1
podman volume rm -f s1check2 >/dev/null 2>&1; podman volume create s1check2 >/dev/null
# sidecar: default rootless network (pasta/slirp) so it can dial host.containers.internal
podman run -d --name s1check2relay --rm -v s1check2:/run/heimdall -v "$(cd "$(dirname "$0")" && pwd)/relay.py:/relay.py:ro" $IMG python3 /relay.py /run/heimdall/agent.sock host.containers.internal 18090 >/dev/null; sleep 2
podman run $BOX_FLAGS -v s1check2:/run/heimdall $IMG python3 -c "$CLIENT" 2>&1 | tail -2
podman rm -f s1check2relay >/dev/null 2>&1; kill $T 2>/dev/null
fi
