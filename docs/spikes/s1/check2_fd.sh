#!/bin/bash
# S1 check 2 (Linux, SELinux enforcing): pre-connected socket FD inherited by the box
# via podman --preserve-fds. Runs inside the Podman VM (Fedora, kernel 7.x); NOT dawnstar.
podman machine ssh -- 'getenforce; python3 -c "
import socket,os,subprocess
a,b=socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
a2=a.dup(); a.close(); a=a2
if b.fileno()!=3:
  os.dup2(b.fileno(),3); b.close()
os.set_inheritable(3,True)
p=subprocess.Popen([\"podman\",\"run\",\"--rm\",\"--network\",\"none\",\"--read-only\",\"--cap-drop=all\",\"--security-opt\",\"no-new-privileges\",\"--userns=keep-id\",\"--preserve-fds\",\"1\",\"docker.io/library/python:3.12-alpine\",\"python3\",\"-c\",\"import socket;s=socket.socket(fileno=3);s.sendall(b\\\"ping-via-fd\\\");print(\\\"BOX GOT\\\",s.recv(100).decode());print(\\\"netdevs:\\\",[l.split(\\\":\\\")[0].strip() for l in open(\\\"/proc/net/dev\\\").read().splitlines()[2:]])\"], pass_fds=(3,), stderr=subprocess.STDOUT)
os.close(3)
a.settimeout(30); d=a.recv(100); print(\"LAUNCHER GOT\",d.decode()); a.sendall(b\"pong:\"+d); p.wait(); print(\"exit\",p.returncode)
"'
