import os, pty, sys, time, signal, subprocess, select
cmd=sys.argv[1:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)
out=b""; end=time.time()+6
while time.time()<end:
    r,_,_=select.select([fd],[],[],0.5)
    if r:
        try: out+=os.read(fd,4096)
        except OSError: break
print("OUTPUT:", out.decode(errors="replace").replace("\r",""))
os.kill(pid, signal.SIGTERM); time.sleep(3)
print("child status:", os.waitpid(pid, os.WNOHANG))
print("remote:", subprocess.run(["podman","machine","ssh","--","pgrep -a sleep || echo no-remote-sleep"],capture_output=True,text=True).stdout.strip())
