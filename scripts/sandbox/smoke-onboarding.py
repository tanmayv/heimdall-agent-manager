#!/usr/bin/env python3
"""Sandbox launcher smoke test (docs/specs/sandboxed-agents.md §5.2, acceptance 3 of M1.2).

Runs the launcher's EXACT podman argv (scripts/sandbox/launcher-args.json, kept equal
to bridge_sandbox_podman_run_args by a bridge unit test) on a Linux host with rootless
Podman, with a real socket on fd 3 as the channel, and fails if the provider CLI shows
an onboarding, trust, login or connectivity prompt instead of its ready screen.
It also checks, inside the running box, that the CLI does not hold fd 3 (only the
forwarder does), that the seed is in the tmpfs HOME, and the box identity.

Opt-in (needs Podman and the image), e.g. inside the Podman VM or on dawnstar:
  python3 -I scripts/sandbox/smoke-onboarding.py --image localhost/ham-sandbox:0.5.161

Exit 0 = pass. What runs is the exact launcher argv PLUS one injected env, a
placeholder credential (CLAUDE_CODE_OAUTH_TOKEN), so the CLI reaches its ready
screen: until M1.5's model endpoint supplies auth, a real M1.2 launch stops at the
provider's login prompt, i.e. a sandboxed agent is not usable before M1.5. Model
calls are not exercised. M1.5 must rerun this test without the injected env
(pass --no-placeholder-credential).
"""
import argparse, json, os, pty, re, select, shutil, socket, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
FAIL_PATTERNS = {
    "onboarding": "Choosethetextstyle",
    "trust": "trustthisfolder",
    "trust2": "Doyoutrustthefiles",
    "login": "Selectloginmethod",
    "dns": "EAI_AGAIN",
    "connectivity": "Unabletoconnect",
    "channel": "thesandboxchanneldidnotcomeup",
}
READY = "bypasspermissionson"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--image", required=True)
    ap.add_argument("--seconds", type=int, default=60)
    ap.add_argument("--dump", action="store_true")
    ap.add_argument("--no-placeholder-credential", action="store_true",
                    help="run the launcher argv unchanged (M1.5+, when the model endpoint supplies auth)")
    a = ap.parse_args()
    instance = "inst_smoke%d" % os.getpid()
    tmp = tempfile.mkdtemp(prefix="ham-sbx-smoke-")
    run_dir, shim_dir = os.path.join(tmp, "run"), os.path.join(tmp, "run.sandbox-bin")
    os.makedirs(run_dir); os.makedirs(shim_dir)
    with open(os.path.join(run_dir, "CLAUDE.md"), "w") as f:
        f.write("# Smoke test\n")
    with open(os.path.join(shim_dir, "ham-ctl"), "w") as f:
        f.write('#!/bin/sh\nexec /usr/local/bin/ham-ctl "$@"\n')
    os.chmod(os.path.join(shim_dir, "ham-ctl"), 0o755)
    os.chmod(tmp, 0o755); os.chmod(run_dir, 0o755)

    with open(os.path.join(HERE, "launcher-args.json")) as f:
        golden = json.load(f)
    sub = {"@INSTANCE@": instance, "@BRIDGE@": "brg_smoke", "@RUN_DIR@": run_dir, "@SHIM_DIR@": shim_dir, "@IMAGE@": a.image}
    args = []
    for x in golden:
        for k, v in sub.items():
            x = x.replace(k, v)
        args.append(x)
    # Placeholder credential (never a secret): M1.5's model endpoint will supply auth.
    if not a.no_placeholder_credential:
        sep = args.index("--")
        args[sep:sep] = ["-e", "CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-PLACEHOLDER-not-a-secret"]
    container = "heimdall-" + instance

    bridge_end, box_end = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    pid, fd = pty.fork()
    if pid == 0:
        os.dup2(box_end.fileno(), 3)
        os.set_inheritable(3, True)
        os.execvp("podman", ["podman"] + args)
    box_end.close()

    buf, t0, result = b"", time.time(), None
    try:
        while time.time() - t0 < a.seconds:
            r, _, _ = select.select([fd, bridge_end], [], [], 0.5)
            if bridge_end in r:
                if not bridge_end.recv(65536):
                    pass  # the box closed the channel
            if fd in r:
                try:
                    chunk = os.read(fd, 65536)
                except OSError:
                    break
                if not chunk:
                    break
                buf += chunk
            flat = strip(buf).replace(" ", "").replace("\n", "")
            for name, pat in FAIL_PATTERNS.items():
                if pat in flat:
                    result = ("FAIL", name)
                    break
            if result:
                break
            if READY in flat and time.time() - t0 > 3:
                result = ("PASS", "ready")
                break
        if result is None:
            result = ("FAIL", "no ready screen within %ds" % a.seconds)
        checks = in_box_checks(container) if result[0] == "PASS" else {}
    finally:
        subprocess.run(["podman", "rm", "--force", "--ignore", "--", container], capture_output=True)
        try:
            os.kill(pid, 9)
        except ProcessLookupError:
            pass
        shutil.rmtree(tmp, ignore_errors=True)

    print("result:", result[0], "(%s)" % result[1])
    print("elapsed_s:", round(time.time() - t0, 1))
    for k, v in checks.items():
        print("%s: %s" % (k, v))
    if a.dump or result[0] != "PASS":
        print("--- last screen ---")
        print("\n".join([l for l in strip(buf).splitlines() if l.strip()][-25:]))
    ok = result[0] == "PASS" and all(v is True for v in checks.values())
    print("SMOKE", "PASS" if ok else "FAIL")
    return 0 if ok else 1


def in_box_checks(container):
    # One shell in the box lists, per process, its command and every socket it holds.
    probe = r'''for p in /proc/[0-9]*; do c=$(tr '\0' ' ' < $p/cmdline 2>/dev/null); [ -n "$c" ] || continue; f3=$(readlink $p/fd/3 2>/dev/null); s=$(for f in $p/fd/*; do readlink $f; done 2>/dev/null | grep '^socket:' | tr '\n' ' '); echo "$f3|$s|$c"; done'''
    out = subprocess.run(["podman", "exec", container, "sh", "-c", probe], capture_output=True, text=True).stdout
    rows = [l.split("|", 2) for l in out.splitlines() if l.count("|") >= 2]
    if os.environ.get("SMOKE_DEBUG"):
        print("--- box processes (fd3|sockets|cmdline) ---\n" + "\n".join("|".join(r)[:160] for r in rows))
    fwd = [r for r in rows if r[2].startswith("ham-ctl sandbox forward")]
    cli = [r for r in rows if r[2].startswith("claude")]
    channel = fwd[0][0] if fwd else ""
    ident = subprocess.run(["podman", "exec", container, "sh", "-c",
                            "id -u; grep CapEff /proc/1/status | tr -s '\\t ' ' '; ls /sys/class/net; test -s $HOME/.claude.json && echo seeded"],
                           capture_output=True, text=True).stdout.split()
    return {
        "forwarder_holds_channel_on_fd3": channel.startswith("socket:"),
        "cli_never_holds_the_channel": bool(cli) and channel.startswith("socket:") and all(channel not in r[1].split() for r in cli),
        "uid_1001": "1001" in ident,
        "no_capabilities": "0000000000000000" in ident,
        "only_loopback": "lo" in ident and "eth0" not in ident,
        "seed_in_tmpfs_home": "seeded" in ident,
    }


def strip(b):
    return re.sub(rb"\x1b\[[0-9;?]*[a-zA-Z]|\x1b\][^\x07]*\x07|\x1b[()][A-Z0-9]", b"", b).decode("utf8", "replace")


if __name__ == "__main__":
    sys.exit(main())
