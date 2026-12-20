import os, pty, sys, time, signal, subprocess, json
IMG="localhost/ham-sandbox@sha256:0dac37471a0b499f4ed4b67f4a1d44378996254ad91368956adf273d6a677e49"
def state(name):
    r=subprocess.run(["container","inspect",name],capture_output=True,text=True)
    if r.returncode!=0: return "gone"
    return json.loads(r.stdout)[0]["status"]["state"]
for how in ["SIGTERM","SIGINT","SIGHUP","SIGKILL","ctrl-c-bytes"]:
    name="a3sig-"+how.lower().replace("-","")
    subprocess.run(["container","delete","--force",name],capture_output=True)
    pid,fd=pty.fork()
    if pid==0:
        os.execvp("container",["container","run","-t","-i","--init","--progress","none","--name",name,"--network","none",IMG,"sh","-c","trap 'echo got-int' INT; sleep 300 & wait; echo after-wait; sleep 300"])
    time.sleep(3)
    before=state(name)
    if how=="ctrl-c-bytes": os.write(fd,b"\x03")
    else: os.kill(pid,getattr(signal,how))
    time.sleep(3)
    try: done=os.waitpid(pid,os.WNOHANG)
    except ChildProcessError: done=("reaped",)
    after=state(name)
    out=b""
    try:
        os.set_blocking(fd,False); out=os.read(fd,4096)
    except Exception: pass
    print(f"{how}: box before={before} after_3s={after} client_wait={done} out={out[-120:]!r}")
    if done==(0,0): os.kill(pid,signal.SIGKILL); os.waitpid(pid,0)
    subprocess.run(["container","delete","--force",name],capture_output=True)
