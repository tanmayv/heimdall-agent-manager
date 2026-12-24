# S1 check 4 inside the hardened box: interactive (PTY) first run with a seeded,
# non-secret ~/.claude.json. Needs: model_proxy.py on 127.0.0.1:18080 (host),
# relay sidecar on volume s1inst -> host.containers.internal:18080, image s1-claude.
import os, pty, time, select, sys, re
seed_cmd = ("node -e 'const n=require(\"net\");n.createServer(c=>{const u=n.connect(\"/run/heimdall/model.sock\");c.pipe(u);u.pipe(c);u.on(\"error\",()=>c.destroy());c.on(\"error\",()=>u.destroy())}).listen(8080,\"127.0.0.1\")' & sleep 0.5; "
            "printf '{\"hasCompletedOnboarding\":true,\"theme\":\"dark\",\"bypassPermissionsModeAccepted\":true,\"projects\":{\"/agent/run\":{\"hasTrustDialogAccepted\":true},\"/work\":{\"hasTrustDialogAccepted\":true}}}' > $HOME/.claude.json; "
            "exec claude --dangerously-skip-permissions")
seed = sys.argv[1] == "seed"
inner = seed_cmd if seed else seed_cmd.replace("printf", "true || printf")
argv = ["podman", "run", "-it", "--rm", "--network", "none", "--cap-drop=all", "--security-opt", "no-new-privileges", "--read-only",
        "--tmpfs", "/home/box:rw,size=256m,mode=1777", "--tmpfs", "/tmp:rw,size=256m", "--tmpfs", "/work:rw,size=64m,mode=1777", "-e", "HOME=/home/box",
        "-v", "s1inst:/run/heimdall", "-v", os.path.expanduser("~/.cache/s1run") + ":/agent/run:ro", "-w", "/agent/run",
        "-e", "ANTHROPIC_BASE_URL=http://127.0.0.1:8080", "-e", "CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-PLACEHOLDER-not-a-secret",
        "--entrypoint", "/bin/sh", "localhost/s1-claude:spike", "-c", inner]
pid, fd = pty.fork()
if pid == 0: os.execvp("podman", argv)
buf = b""; t0 = time.time(); sent = False
LIMIT = 90 if seed else 25
while time.time() - t0 < LIMIT:
    r, _, _ = select.select([fd], [], [], 0.5)
    if r:
        try: buf += os.read(fd, 65536)
        except OSError: break
    if seed and not sent and b"bypass" in buf and time.time() - t0 > 8:
        os.write(fd, b"Reply with exactly: BOX_INTERACTIVE_OK\r"); sent = True; t_sent = time.time()
    if sent and buf.count(b"BOX_INTERACTIVE_OK") >= 2 and time.time() - t_sent > 3: break
    if not seed and (b"Choose the text style" in buf or b"Choosethetextstyle" in buf.replace(b" ", b"")): break
os.kill(pid, 9)
text = re.sub(rb"\x1b\[[0-9;?]*[a-zA-Z]|\x1b\][^\x07]*\x07|\x1b[()][A-Z0-9]", b"", buf).decode("utf8", "replace")
flat = text.replace(" ", "")
print("mode:", "seeded" if seed else "unseeded")
print("onboarding_prompt_seen:", "Choosethetextstyle" in flat)
print("bypass_banner_seen:", "bypasspermissionson" in flat)
print("reply_seen:", flat.count("BOX_INTERACTIVE_OK") >= 2)
print("elapsed_s:", round(time.time() - t0, 1))
if os.environ.get("DUMP"): print("--- last screen ---"); print("\n".join([l for l in text.splitlines() if l.strip()][-30:]))
