import os, pty, sys, time, signal, subprocess, json, glob, shutil
H=os.path.expanduser("~/.cache/a3")
CTL=H+"/ham-ctl-darwin"; IMG="localhost/ham-sandbox@sha256:0dac37471a0b499f4ed4b67f4a1d44378996254ad91368956adf273d6a677e49"
L=H+"/wlogs"; shutil.rmtree(L,ignore_errors=True); os.makedirs(L)
def exists(n): return subprocess.run(["container","inspect",n],capture_output=True).returncode==0
def box(n,cmd): return ["/opt/homebrew/bin/container","run","-t","-i","--init","--progress","none","--name",n,"--label","org.heimdall.sandbox.bridge=brg_w","--network","none","--entrypoint","/bin/sh",IMG,"-c",cmd]
def rec(i):
    p=f"{L}/{i}.jsonl"; return open(p).read().strip() if os.path.exists(p) else "(no record)"
def spawn(argv):
    pid,fd=pty.fork()
    if pid==0: os.execv(argv[0],argv)
    return pid,fd
def drain(fd):
    try:
        os.set_blocking(fd,False); return os.read(fd,65536)
    except Exception: return b""
# 1. SIGTERM to the wrapper
n="heimdall-inst_a3w"; subprocess.run(["container","delete","--force",n],capture_output=True)
pid,fd=spawn([CTL,"sandbox","launch","--runtime","apple","--instance","inst_a3w","--container",n,"--log-dir",L,"--wall-clock","0","--"]+box(n,"sleep 300"))
time.sleep(4); t=time.time(); os.kill(pid,signal.SIGTERM); _,st=os.waitpid(pid,0)
print(f"1 SIGTERM wrapper: exited {os.waitstatus_to_exitcode(st)} after {time.time()-t:.1f}s, box exists={exists(n)}\n  record={rec('inst_a3w')}")
# 2. wall clock 2 s
n="heimdall-inst_a3c"; subprocess.run(["container","delete","--force",n],capture_output=True)
t=time.time(); pid,fd=spawn([CTL,"sandbox","launch","--runtime","apple","--instance","inst_a3c","--container",n,"--log-dir",L,"--wall-clock","2","--"]+box(n,"echo hello-from-box; sleep 300"))
_,st=os.waitpid(pid,0)
print(f"2 wall clock: exited {os.waitstatus_to_exitcode(st)} after {time.time()-t:.1f}s, box exists={exists(n)}\n  record={rec('inst_a3c')}")
logs=glob.glob(f"{L}/inst_a3c-*.log"); print("  log:", open(logs[0]).read().strip()[:80] if logs else "(none)")
# 3. orphan: client SIGKILLed, box keeps running; sandbox reap finishes it
n="heimdall-inst_a3o"; subprocess.run(["container","delete","--force",n],capture_output=True)
pid,fd=spawn(box(n,"sleep 300")); time.sleep(4); os.kill(pid,signal.SIGKILL); os.waitpid(pid,0)
print(f"3 orphan: box running after client SIGKILL={exists(n)}")
ids=json.loads(subprocess.run(["container","list","--all","--format","json"],capture_output=True,text=True).stdout)
print("  listed by label:", [e["configuration"]["id"] for e in ids if e["configuration"].get("labels",{}).get("org.heimdall.sandbox.bridge")=="brg_w"])
t=time.time(); r=subprocess.run([CTL,"sandbox","reap","--instance","inst_a3o","--container",n,"--log-dir",L,"--runtime","apple","--container-cli","/opt/homebrew/bin/container"],capture_output=True,text=True)
print(f"  reap rc={r.returncode} in {time.time()-t:.1f}s, box exists={exists(n)}\n  record={rec('inst_a3o')}")
r2=subprocess.run([CTL,"sandbox","reap","--instance","inst_a3o","--container",n,"--log-dir",L,"--runtime","apple","--container-cli","/opt/homebrew/bin/container"],capture_output=True,text=True)
print("  second reap rc=",r2.returncode, "records=",len(rec('inst_a3o').splitlines()))
