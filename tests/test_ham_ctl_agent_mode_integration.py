#!/usr/bin/env python3
"""Integration test for ham-ctl agent mode against a mock local Bridge endpoint.

Builds ham-ctl, stands up a mock JSONL v1 TCP endpoint, and drives the real
`ham-ctl agent` binary through the local endpoint contract (RTE2E-7):
- request envelope (v=1, id, token, method, params),
- success response passthrough,
- clear offline error when the endpoint is unreachable.
"""
import base64
import json
import struct
import os
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path
from http.server import BaseHTTPRequestHandler, HTTPServer

ROOT = Path(__file__).resolve().parents[1]
BIN = Path(os.environ.get("HAM_CTL_BIN", "/tmp/test-ham-ctl" if Path("/tmp/test-ham-ctl").exists() else "/tmp/ham-ctl-rte2e7/bin/ham-ctl"))


def require(cond, msg):
    if not cond:
        print(f"FAIL: {msg}", file=sys.stderr)
        sys.exit(1)


def build_binary(out_path: Path):
    import shutil
    odin = os.environ.get("ODIN") or shutil.which("odin")
    res = None
    if odin and os.environ.get("IN_NIX_SHELL"):
        res = subprocess.run([odin, "build", "src/ctl", "-collection:odin_test=src", f"-out:{out_path}"], cwd=ROOT, capture_output=True, text=True)
    if res is None or res.returncode != 0:
        res = subprocess.run(["nix", "develop", "--command", "odin", "build", "src/ctl", "-collection:odin_test=src", f"-out:{out_path}"], cwd=ROOT, capture_output=True, text=True)
    require(res.returncode == 0, f"ham-ctl build failed: {res.stderr}")


class MockEndpoint:
    """A one-shot JSONL v1 TCP endpoint that captures the request and replies."""

    def __init__(self):
        self.listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(1)
        self.port = self.listener.getsockname()[1]
        self.captured = None
        self.reply = '{"v":1,"id":"ham-ctl-agent","ok":true,"data":{"agent_instance_id":"inst_mock"}}'

    def serve_once(self):
        conn, _ = self.listener.accept()
        conn.settimeout(5)
        try:
            data = b""
            while b"\n" not in data:
                chunk = conn.recv(4096)
                if not chunk:
                    break
                data += chunk
            self.captured = data.decode().strip()
            conn.sendall((self.reply + "\n").encode())
        finally:
            conn.close()

    def close(self):
        self.listener.close()


def fixture_vault():
    # HKR2 with one synthetic epoch. Never use a developer's real keyring.
    user = b"cli-scope-test"
    raw = b"HKR2" + struct.pack(">H", len(user)) + user + bytes(range(1, 9))
    raw += struct.pack(">IHI", 1, 1, 1) + bytes(range(32))
    return base64.b64encode(raw).decode("ascii")


def run_agent(args, env_extra=None):
    env = dict(os.environ, HEIMDALL_VAULT_KEYRING=fixture_vault())
    if env_extra:
        env.update(env_extra)
    proc = subprocess.run(
        [str(BIN), "agent"] + args,
        capture_output=True, text=True, timeout=15, env=env,
    )
    return proc


def verify_operator_memory_wire():
    received = []

    class Capture(BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers["Content-Length"]))
            received.append((self.path, json.loads(body)))
            self.send_response(201)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"data":{"memory_id":"mem_wire"}}')

        def log_message(self, *args):
            pass

    with HTTPServer(("127.0.0.1", 0), Capture) as hub:
        worker = threading.Thread(target=hub.serve_forever, kwargs={"poll_interval": 0.05})
        worker.start()
        try:
            url = f"http://127.0.0.1:{hub.server_port}"
            cmd = [str(BIN), "hub", "--hub-url", url, "--user-token", "fixture-oidc", "memories"]
            fields = ["--global", "--template", "tmpl_reviewer", "--agent", "agt_reviewer", "--title", "private title",
                      "--description", "private description", "--evidence", "private evidence"]
            env = dict(os.environ, HEIMDALL_VAULT_KEYRING=fixture_vault())
            for args, stdin in [(["create", "--body", "private argv body"], ""), (["propose", "--stdin"], "private stdin body")]:
                proc = subprocess.run(cmd + fields + args, input=stdin, text=True, capture_output=True, timeout=15, env=env)
                require(proc.returncode == 0, f"operator memory write failed: {proc.stdout}")
            require(len(received) == 2, "both operator writes must reach the mock Hub")
            for path, payload in received:
                require(path == "/api/v1/memories", f"unexpected memory write path: {path}")
                for field in ("title", "description", "body", "evidence"):
                    require(payload[field].startswith("vault:v2:") and "private " not in payload[field],
                            f"operator {field} must cross the wire sealed")
                require(payload.get("scope") == "global" and payload.get("template_id") == "tmpl_reviewer"
                        and payload.get("agent_id") == "agt_reviewer",
                        "scope metadata, including the optional agent, must remain clear")
                require("agent_ids" not in payload, "--agent must send one agent_id, never agent_ids")
            for name in ("HEIMDALL_VAULT_KEYRING", "HEIMDALL_BRIDGE_ENDPOINT", "HEIMDALL_AGENT_TOKEN",
                         "HEIMDALL_AGENT_INSTANCE_ID"):
                env.pop(name, None)
            proc = subprocess.run(cmd + fields + ["create", "--body", "locked private body"],
                                  text=True, capture_output=True, timeout=15, env=env)
            require(proc.returncode != 0 and "vault keyring unavailable" in proc.stdout,
                    "operator without a key must get the local vault refusal")
            require(len(received) == 2, "no operator request may be sent without a key")
        finally:
            hub.shutdown()
            worker.join()


def main():
    global BIN
    import shutil
    import tempfile
    tmp_dir = None
    if not os.environ.get("HAM_CTL_BIN") or not BIN.exists():
        tmp_dir = Path(tempfile.mkdtemp(prefix="ham-ctl-rte2e7-"))
        BIN = tmp_dir / "ham-ctl"
        build_binary(BIN)
    require(BIN.exists(), "ham-ctl binary must build")

    # --- missing endpoint/token -> usage -----------------------------------
    proc = run_agent(["--bridge-endpoint", "tcp:127.0.0.1:1", "context"],
                     env_extra={"HEIMDALL_AGENT_TOKEN": "hlat_test"})
    require(proc.returncode != 0 or "reachable" in proc.stdout,
            "missing endpoint should not silently succeed")

    # --- offline endpoint -> clear error -----------------------------------
    proc = run_agent(["--bridge-endpoint", "tcp:127.0.0.1:1",
                      "--agent-token", "hlat_test", "context"])
    require("reachable" in proc.stdout,
            f"offline endpoint must report clear error; got: {proc.stdout!r}")

    # --- live endpoint: context.get round-trip -----------------------------
    mock = MockEndpoint()
    t = threading.Thread(target=mock.serve_once)
    t.start()
    proc = run_agent([
        "--bridge-endpoint", f"tcp:127.0.0.1:{mock.port}",
        "--agent-token", "hlat_test_token", "context",
    ])
    t.join(timeout=10)
    mock.close()

    require(proc.returncode == 0, f"agent context should succeed; stderr={proc.stderr!r}")
    require(mock.captured is not None, "endpoint must capture the request line")
    req = json.loads(mock.captured)
    require(req["v"] == 1, "request must declare protocol v1")
    require(req["token"] == "hlat_test_token", "request must carry the local agent token")
    require(req["method"] == "agent.context.get", "request method must be agent.context.get")
    require("params" in req, "request must carry params object")
    require("agent_instance_id" in proc.stdout,
            f"stdout must pass through the endpoint data; got: {proc.stdout!r}")

    # --- env discovery (no flags) ------------------------------------------
    mock2 = MockEndpoint()
    t2 = threading.Thread(target=mock2.serve_once)
    t2.start()
    proc2 = run_agent(["start-success"],
                      env_extra={
                          "HEIMDALL_BRIDGE_ENDPOINT": f"tcp:127.0.0.1:{mock2.port}",
                          "HEIMDALL_AGENT_TOKEN": "hlat_env_token",
                      })
    t2.join(timeout=10)
    mock2.close()
    require(mock2.captured is not None, "env-based endpoint discovery must connect")
    req2 = json.loads(mock2.captured)
    require(req2["token"] == "hlat_env_token",
            "token must be discovered from HEIMDALL_AGENT_TOKEN env")
    require(req2["method"] == "agent.start_success",
            "start-success subcommand must map to agent.start_success")

    help_text = run_agent(["memory", "--help"]).stdout
    proposal_help = help_text.split("  propose --type", 1)[-1].split("  create --type", 1)[0]
    require("--project <id> | --global" in proposal_help and "--template <id>" in proposal_help
            and "--agent <agt_id>" in proposal_help,
            "rendered memory proposal help must describe the supported scope")
    require("--agent-ids" not in proposal_help and "--bridge-ids" not in proposal_help,
            "legacy targeting belongs only in list help")
    require("use your current project by default" in help_text and "caller's own agent" not in help_text,
            "rendered help must explain the project default")

    # --- H8: memory propose forwards scope flags into params ----------------
    # Only the selected project, role and optional agent cross the proposal wire.
    mock3 = MockEndpoint()
    t3 = threading.Thread(target=mock3.serve_once)
    t3.start()
    proc3 = run_agent([
        "--bridge-endpoint", f"tcp:127.0.0.1:{mock3.port}",
        "--agent-token", "hlat_mem", "memory", "propose",
        "--type", "habit", "--title", "Reviewer checklist", "--body", "do X",
        "--template", "tmpl_rev", "--project", "proj_1", "--agent", "agt_9",
    ])
    t3.join(timeout=10)
    mock3.close()
    require(mock3.captured is not None, "memory propose must reach the endpoint")
    req3 = json.loads(mock3.captured)
    require(req3["method"] == "agent.memory.propose",
            "memory propose must map to agent.memory.propose")
    p3 = req3["params"]
    require(p3.get("type") == "habit" and p3.get("title", "").startswith("vault:v2:"),
            "type is readable but title must be sealed")
    require(p3.get("scope") == "project" and p3.get("project_id") == "proj_1",
            "--project must select one project")
    require(p3.get("template_id") == "tmpl_rev", "--template must select one role")
    require(p3.get("agent_id") == "agt_9", "--agent must select one agent")
    require(not {"agent_ids", "bridge_ids", "project_ids", "template_ids"}.intersection(p3),
            "legacy targeting fields must not cross the wire")

    # No scope flags lets the Hub use the current project.
    mock4 = MockEndpoint()
    t4 = threading.Thread(target=mock4.serve_once)
    t4.start()
    proc4 = run_agent([
        "--bridge-endpoint", f"tcp:127.0.0.1:{mock4.port}",
        "--agent-token", "hlat_mem", "memory", "propose",
        "--type", "fact", "--title", "No scope",
    ])
    t4.join(timeout=10)
    mock4.close()
    req4 = json.loads(mock4.captured)
    p4 = req4["params"]
    require(not {"scope", "project_id", "template_id", "agent_id"}.intersection(p4),
            "omitted scope must not broaden the audience or opt out of the server default")
    # --- cards create ------------------------------------------------------
    mock5 = MockEndpoint()
    t5 = threading.Thread(target=mock5.serve_once)
    t5.start()
    proc5 = run_agent([
        "--bridge-endpoint", f"tcp:127.0.0.1:{mock5.port}",
        "--agent-token", "hlat_card", "cards", "create",
        "--title", "Review PR", "--rationale", "Needs audit",
        "--operations", '[{"type":"task.create"}]',
        "--guard", '{"chain_idle":true}',
    ])
    t5.join(timeout=10)
    mock5.close()
    require(mock5.captured is not None, "cards create must reach endpoint")
    req5 = json.loads(mock5.captured)
    require(req5["method"] == "agent.cards.create", "cards create method must match")
    p5 = req5["params"]
    require(p5.get("title", "").startswith("vault:v2:"), "card title must be sealed")
    require(p5.get("rationale", "").startswith("vault:v2:"), "card rationale must be sealed")
    require(p5.get("operations") == [{"type": "task.create"}], "operations must match")
    require(p5.get("guard") == {"chain_idle": True}, "guard must match")

    # --- cards list --------------------------------------------------------
    mock6 = MockEndpoint()
    t6 = threading.Thread(target=mock6.serve_once)
    t6.start()
    proc6 = run_agent([
        "--bridge-endpoint", f"tcp:127.0.0.1:{mock6.port}",
        "--agent-token", "hlat_card", "cards", "list",
        "--status", "pending", "--scope", "project",
    ])
    t6.join(timeout=10)
    mock6.close()
    req6 = json.loads(mock6.captured)
    require(req6["method"] == "agent.cards.list", "cards list method must match")
    require(req6["params"].get("status") == "pending", "status filter must match")
    require(req6["params"].get("scope") == "project", "scope filter must match")

    # --- cards show --------------------------------------------------------
    mock7 = MockEndpoint()
    t7 = threading.Thread(target=mock7.serve_once)
    t7.start()
    proc7 = run_agent([
        "--bridge-endpoint", f"tcp:127.0.0.1:{mock7.port}",
        "--agent-token", "hlat_card", "cards", "show", "crd_abc123",
    ])
    t7.join(timeout=10)
    mock7.close()
    req7 = json.loads(mock7.captured)
    require(req7["method"] == "agent.cards.show", "cards show method must match")
    require(req7["params"].get("card_id") == "crd_abc123", "card_id must match")

    # --- cards discard -----------------------------------------------------
    mock8 = MockEndpoint()
    t8 = threading.Thread(target=mock8.serve_once)
    t8.start()
    proc8 = run_agent([
        "--bridge-endpoint", f"tcp:127.0.0.1:{mock8.port}",
        "--agent-token", "hlat_card", "cards", "discard", "crd_abc123",
    ])
    t8.join(timeout=10)
    mock8.close()
    req8 = json.loads(mock8.captured)
    require(req8["method"] == "agent.cards.discard", "cards discard method must match")
    require(req8["params"].get("card_id") == "crd_abc123", "card_id must match")

    # --- cards accept ------------------------------------------------------
    mock9 = MockEndpoint()
    t9 = threading.Thread(target=mock9.serve_once)
    t9.start()
    proc9 = run_agent([
        "--bridge-endpoint", f"tcp:127.0.0.1:{mock9.port}",
        "--agent-token", "hlat_card", "cards", "accept", "crd_abc123",
    ])
    t9.join(timeout=10)
    mock9.close()
    req9 = json.loads(mock9.captured)
    require(req9["method"] == "agent.cards.accept", "cards accept method must match")
    require(req9["params"].get("card_id") == "crd_abc123", "card_id must match")

    verify_operator_memory_wire()
    print("PASS: ham-ctl agent mode and sealed operator memory integration")


if __name__ == "__main__":
    main()
