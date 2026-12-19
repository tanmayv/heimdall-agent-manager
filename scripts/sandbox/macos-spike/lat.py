import subprocess,time,statistics,socket,threading,os,math,sys
def listener(port,n):
    s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(("127.0.0.1",port)); s.listen(8)
    for _ in range(n):
        c,_=s.accept(); d=c.recv(64); c.sendall(b"pong"); c.close()
N=int(sys.argv[1]) if len(sys.argv)>1 else 20; port=47130
IMAGE=os.environ.get("SPIKE_IMAGE","localhost/ham-sandbox:m15r1")
threading.Thread(target=listener,args=(port,N),daemon=True).start()
ssh=[os.path.join(os.path.dirname(os.path.abspath(__file__)),"sshvm.sh")]
def t(cmd):
    a=time.time(); r=subprocess.run(cmd,capture_output=True,text=True); return (time.time()-a)*1000, r
ssh_only=[t(ssh+["true"])[0] for _ in range(N)]
box="exec 3<>/dev/tcp/192.168.127.254/%d && podman run --rm --preserve-fds 1 --network none --read-only --cap-drop=all --security-opt no-new-privileges --userns=keep-id --pids-limit 256 --memory 512m %s sh -c 'echo ping >&3; head -c 4 <&3'"%(port,IMAGE)
full=[]
for _ in range(N):
    ms,r=t(ssh+[box]); full.append(ms)
    assert "pong" in r.stdout, r.stdout+r.stderr
def q(x):
    # nearest-rank percentiles
    x=sorted(x); r=lambda p: x[max(0,math.ceil(p/100*len(x))-1)]
    return "n=%d p50=%.0fms p95=%.0fms max=%.0fms"%(len(x), r(50), r(95), x[-1])
print("ssh -tt round trip:", q(ssh_only)); print("ssh + tcp dial + hardened box + fd round trip:", q(full))
