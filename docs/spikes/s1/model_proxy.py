# S1 check 1: plain-HTTP model endpoint. Strips box credentials, injects the real one, TLS upstream.
import http.server, http.client, json, os, sys, threading
UP = "api.anthropic.com"
MODE = os.environ.get("INJECT_MODE", "oauth")           # oauth | apikey
REAL = os.environ.pop("REAL_CRED", "")                  # never logged
ALLOW = ("/v1/messages",)                               # path allowlist (prefix)
LOG = open(os.environ.get("PROXY_LOG", "/tmp/s1/model_proxy.log"), "a")
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self): self.fwd()
    def do_GET(self): self.fwd()
    def fwd(self):
        path = self.path.split("?")[0]
        box_auth = {k: ("present" if self.headers.get(k) else "absent") for k in ("authorization", "x-api-key")}
        if not path.startswith(ALLOW):
            LOG.write(json.dumps({"path": path, "decision": "deny_path", "box_auth": box_auth}) + "\n"); LOG.flush()
            self.send_response(403); self.end_headers(); return
        body = self.rfile.read(int(self.headers.get("content-length") or 0))
        hdrs = {k: v for k, v in self.headers.items() if k.lower() not in ("authorization", "x-api-key", "host", "content-length", "connection", "accept-encoding")}
        if MODE == "oauth": hdrs["authorization"] = "Bearer " + REAL
        else: hdrs["x-api-key"] = REAL
        c = http.client.HTTPSConnection(UP, timeout=120)
        c.request(self.command, self.path, body=body, headers=hdrs)
        r = c.getresponse(); data = r.read()
        LOG.write(json.dumps({"path": path, "status": r.status, "box_auth": box_auth, "beta": self.headers.get("anthropic-beta", ""), "kept_headers": sorted(k.lower() for k in hdrs if k.lower() not in ("authorization", "x-api-key"))}) + "\n"); LOG.flush()
        self.send_response(r.status)
        for k, v in r.getheaders():
            if k.lower() not in ("transfer-encoding", "connection", "content-length", "content-encoding"): self.send_header(k, v)
        self.send_header("content-length", str(len(data))); self.end_headers(); self.wfile.write(data)
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
