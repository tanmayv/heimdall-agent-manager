import os, pty, time, select, sys, re, tempfile, subprocess
home = tempfile.mkdtemp(prefix="/tmp/s1pty.")
import json
if os.environ.get("SEED") == "1":
    proj = os.path.realpath(sys.argv[1])
    json.dump({"hasCompletedOnboarding": True, "theme": "dark", "bypassPermissionsModeAccepted": True,
               "projects": {proj: {"hasTrustDialogAccepted": True, "hasCompletedProjectOnboarding": True}}},
              open(os.path.join(home, ".claude.json"), "w"))
env = {"PATH": os.environ["PATH"], "HOME": home, "TERM": "xterm-256color",
       "ANTHROPIC_BASE_URL": "http://127.0.0.1:18080", "CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat01-PLACEHOLDER-not-a-secret"}
pid, fd = pty.fork()
if pid == 0:
    os.chdir(sys.argv[1]); os.execvpe("claude", ["claude", "--dangerously-skip-permissions"], env)
buf = b""; end = time.time() + 15
while time.time() < end:
    r, _, _ = select.select([fd], [], [], 0.5)
    if r:
        try: buf += os.read(fd, 65536)
        except OSError: break
if os.environ.get("SEED") == "1":
    os.write(fd, b"Reply with exactly: SANDBOX_INTERACTIVE_OK\r")
    end2 = time.time() + 25
    while time.time() < end2:
        r, _, _ = select.select([fd], [], [], 0.5)
        if r:
            try: buf += os.read(fd, 65536)
            except OSError: break
        if b"SANDBOX_INTERACTIVE_OK" in buf.split(b"Reply with exactly")[-1]: break
os.kill(pid, 9)
text = re.sub(rb"\x1b\[[0-9;?]*[a-zA-Z]|\x1b\][^\x07]*\x07|\x1b[()][A-Z0-9]", b"", buf).decode("utf8", "replace")
lines = [l.strip() for l in text.splitlines() if l.strip()]
print("\n".join(lines[-25:]))
