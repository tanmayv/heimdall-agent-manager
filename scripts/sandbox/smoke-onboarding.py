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

Exit 0 = pass.

Since M1.5 the launcher argv itself carries the routes out: ANTHROPIC_BASE_URL at
the in-box model endpoint, HTTPS_PROXY at the in-box egress proxy, and a NON-SECRET
placeholder credential (the bridge injects the real one). Run it unchanged with
--no-placeholder-credential. The harness plays the bridge's side of the channel:
it answers tunnel streams (sandboxchan tunnel.odin), refuses egress, and serves
the model stream with a canned reply, then types a prompt and requires the reply
on screen. So "auth via the model endpoint" is exercised end to end: the CLI's
request travels box -> forwarder -> channel and carries only the placeholder.
(Without the flag, the M1.2 behaviour: one extra injected placeholder env.)
"""
import argparse, json, os, pty, re, select, shutil, socket, struct, subprocess, sys, tempfile, time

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
TUNNEL_BIT = 0x80000000
PLACEHOLDER = "heimdall-sandbox-placeholder-not-a-secret"
MODEL_REPLY = "SMOKE_MODEL_OK"


class FakeBridge:
    """The bridge's end of the channel: tunnel streams only (sandboxchan tunnel.odin)."""

    def __init__(self, sock):
        self.sock, self.buf, self.streams, self.requests = sock, b"", {}, []

    def send(self, sid, payload):
        self.sock.sendall(struct.pack(">II", len(payload) + 4, sid) + payload)

    def feed(self, data):
        self.buf += data
        while len(self.buf) >= 8:
            n, sid = struct.unpack(">II", self.buf[:8])
            if len(self.buf) < 4 + n:
                return
            payload, self.buf = self.buf[8:4 + n], self.buf[4 + n:]
            if sid & TUNNEL_BIT and payload:
                self.tunnel(sid, payload[:1], payload[1:])

    def tunnel(self, sid, op, body):
        if op == b"O":
            self.streams[sid] = {"kind": body.decode(), "buf": b""}
        elif op == b"D" and sid in self.streams:
            self.send(sid, b"W" + struct.pack(">I", len(body)))
            st = self.streams[sid]
            st["buf"] += body
            if st["kind"] == "egress":
                if b"\r\n\r\n" in st["buf"]:
                    self.write(sid, b"HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\nconnection: close\r\n\r\n")
                    self.send(sid, b"E")
            else:
                self.serve_model(sid, st)
        elif op in (b"E", b"X"):
            self.streams.pop(sid, None) if op == b"X" else None

    def write(self, sid, data):
        for i in range(0, len(data), 32768):
            self.send(sid, b"D" + data[i:i + 32768])

    def serve_model(self, sid, st):
        while True:
            he = st["buf"].find(b"\r\n\r\n")
            if he < 0:
                return
            head = st["buf"][:he].decode("latin1")
            lines = head.split("\r\n")
            hdrs = {}
            for l in lines[1:]:
                k, _, v = l.partition(":")
                hdrs[k.strip().lower()] = v.strip()
            cl = int(hdrs.get("content-length", "0"))
            if len(st["buf"]) < he + 4 + cl:
                return
            body, st["buf"] = st["buf"][he + 4:he + 4 + cl], st["buf"][he + 4 + cl:]
            self.requests.append({"line": lines[0], "headers": hdrs})
            try:
                req = json.loads(body or b"{}")
            except ValueError:
                req = {}
            model = req.get("model", "claude")
            msg = {"id": "msg_smoke", "type": "message", "role": "assistant", "model": model,
                   "content": [{"type": "text", "text": MODEL_REPLY}], "stop_reason": "end_turn",
                   "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}
            if "count_tokens" in lines[0]:
                out, ctype = json.dumps({"input_tokens": 1}).encode(), "application/json"
            elif req.get("stream"):
                start = dict(msg, content=[], stop_reason=None)
                ev = [("message_start", {"type": "message_start", "message": start}),
                      ("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
                      ("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": MODEL_REPLY}}),
                      ("content_block_stop", {"type": "content_block_stop", "index": 0}),
                      ("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 1}}),
                      ("message_stop", {"type": "message_stop"})]
                out = "".join("event: %s\ndata: %s\n\n" % (n, json.dumps(d)) for n, d in ev).encode()
                ctype = "text/event-stream"
            else:
                out, ctype = json.dumps(msg).encode(), "application/json"
            self.write(sid, ("HTTP/1.1 200 OK\r\ncontent-type: %s\r\ncontent-length: %d\r\n\r\n" % (ctype, len(out))).encode() + out)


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

    fb = FakeBridge(bridge_end)
    buf, t0, result = b"", time.time(), None
    prompted_at = None
    try:
        while time.time() - t0 < a.seconds:
            r, _, _ = select.select([fd, bridge_end], [], [], 0.5)
            if bridge_end in r:
                data = bridge_end.recv(65536)
                if data:
                    fb.feed(data)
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
            if READY in flat and time.time() - t0 > 3 and prompted_at is None:
                if not a.no_placeholder_credential:
                    result = ("PASS", "ready")
                    break
                # M1.5: one real prompt; the reply must come back through the model endpoint.
                os.write(fd, b"Reply with the smoke word")
                time.sleep(0.5)
                os.write(fd, b"\r")
                prompted_at = time.time()
            if prompted_at is not None and MODEL_REPLY in flat:
                result = ("PASS", "ready, and a prompt answered through the model endpoint")
                break
        if result is None:
            result = ("FAIL", "no ready screen within %ds" % a.seconds)
        checks = in_box_checks(container) if result[0] == "PASS" else {}
        if a.no_placeholder_credential and result[0] == "PASS":
            msgs = [r for r in fb.requests if r["line"].startswith("POST /v1/messages")]
            checks["model_requests_via_endpoint"] = len(msgs) > 0
            checks["box_sends_only_the_placeholder"] = bool(msgs) and all(
                r["headers"].get("authorization") == "Bearer " + PLACEHOLDER and "x-api-key" not in r["headers"] for r in msgs)
            checks["env_has_no_real_credential"] = env_check(container)
            print("model_paths_requested:", sorted({r["line"].split(" ")[1].split("?")[0] for r in fb.requests}))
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


def env_check(container):
    """The box env holds the endpoint, the proxy and only the placeholder credential."""
    env = subprocess.run(["podman", "exec", container, "env"], capture_output=True, text=True).stdout
    kv = dict(l.split("=", 1) for l in env.splitlines() if "=" in l)
    creds = {k: v for k, v in kv.items() if any(x in k for x in ("API_KEY", "AUTH_TOKEN", "OAUTH"))}
    return (kv.get("ANTHROPIC_BASE_URL") == "http://127.0.0.1:8080" and kv.get("HTTPS_PROXY") == "http://127.0.0.1:3128"
            and creds == {"ANTHROPIC_AUTH_TOKEN": PLACEHOLDER})


def strip(b):
    return re.sub(rb"\x1b\[[0-9;?]*[a-zA-Z]|\x1b\][^\x07]*\x07|\x1b[()][A-Z0-9]", b"", b).decode("utf8", "replace")


if __name__ == "__main__":
    sys.exit(main())
