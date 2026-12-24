#!/usr/bin/env python3
"""Run a command under a PTY the way ham-pty-host does, set a window size,
print what the remote side saw, send a signal to the local client, and report
the child status, any remote leftover and (optionally) a container's state.

usage: ptytest.py [--signal TERM|KILL|INT] [--container NAME] [--remote-grep PATTERN] -- cmd...
"""
import os, pty, sys, time, signal, subprocess, select, fcntl, termios, struct, argparse
ap = argparse.ArgumentParser()
ap.add_argument("--signal", default="TERM")
ap.add_argument("--container", default="")
ap.add_argument("--remote-grep", default="sleep 30")
ap.add_argument("--rows", type=int, default=40)
ap.add_argument("--cols", type=int, default=132)
ap.add_argument("cmd", nargs=argparse.REMAINDER)
a = ap.parse_args()
cmd = a.cmd[1:] if a.cmd and a.cmd[0] == "--" else a.cmd
pid, fd = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", a.rows, a.cols, 0, 0))
out = b""; end = time.time() + 8
while time.time() < end:
    r, _, _ = select.select([fd], [], [], 0.5)
    if r:
        try: out += os.read(fd, 4096)
        except OSError: break
print("CMD:", " ".join(cmd))
print("WINSIZE SET:", a.rows, a.cols)
print("OUTPUT:", out.decode(errors="replace").replace("\r", "").strip())
os.kill(pid, getattr(signal, "SIG" + a.signal)); t0 = time.time(); time.sleep(1)
print("SIGNAL:", "SIG" + a.signal, "child status:", os.waitpid(pid, os.WNOHANG))
sh = lambda c: subprocess.run(["podman", "machine", "ssh", "--", c], capture_output=True, text=True).stdout.strip()
print("REMOTE (pgrep -af %r):" % a.remote_grep, sh("pgrep -af '%s' || echo none" % a.remote_grep))
if a.container:
    st = subprocess.run(["podman", "ps", "-a", "--filter", "name=^" + a.container + "$", "--format", "{{.Status}}"], capture_output=True, text=True).stdout.strip()
    print("CONTAINER %s after %.1fs: %s" % (a.container, time.time() - t0, st or "absent"))
    subprocess.run(["podman", "rm", "-f", a.container], capture_output=True)
