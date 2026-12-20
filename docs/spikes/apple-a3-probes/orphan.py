import os, pty, time, signal, subprocess, json
IMG="localhost/ham-sandbox@sha256:0dac37471a0b499f4ed4b67f4a1d44378996254ad91368956adf273d6a677e49"
def st(n):
    r=subprocess.run(["container","inspect",n],capture_output=True,text=True)
    return json.loads(r.stdout)[0]["status"]["state"] if r.returncode==0 else "gone"
for sig in ["SIGKILL","SIGHUP"]:
    n="a3orph"+sig.lower(); subprocess.run(["container","delete","--force",n],capture_output=True)
    pid,fd=pty.fork()
    if pid==0: os.execvp("container",["container","run","-t","-i","--init","--progress","none","--name",n,"--label","org.heimdall.sandbox.bridge=brg_w","--network","none","--entrypoint","/bin/sh",IMG,"-c","sleep 300"])
    time.sleep(4); print(sig,"before",st(n)); os.kill(pid,getattr(signal,sig)); os.waitpid(pid,0)
    for t in [0,1,3,6,10]:
        time.sleep(t if t==0 else 1 if t==1 else t-[0,1,3,6,10][[0,1,3,6,10].index(t)-1])
        print(f"  t+{t}s:",st(n))
    subprocess.run(["container","delete","--force",n],capture_output=True)
