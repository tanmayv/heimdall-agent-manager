#!/usr/bin/env bash
# security-checks.sh — the scripted in-box security checks of
# docs/specs/sandboxed-agents.md §8, run against a LIVE sandbox box.
#
# Usage: scripts/sandbox/security-checks.sh <container> [--label <platform label>]
#
#   <container>  the box, e.g. heimdall-inst_123 (see `podman ps`)
#   --label      text printed with every result (default: "<uname -s>/podman")
#
# Each check prints PASS/FAIL with its evidence; the exit status is the number
# of failures (0 = all passed). Checks that need a full task submit (git
# filter/alternates/hook planting, bundle-ingest refusals, submit base check)
# are covered by bridge unit tests and the end-to-end demo, not here.
#
# The script only reads and probes; it changes nothing on the host. It works
# the same on Linux (rootless Podman) and macOS (podman remote into the VM).
set -uo pipefail

box="${1:?usage: security-checks.sh <container> [--label L]}"
shift
label="$(uname -s)/podman"
while (($#)); do
	case "$1" in
	--label) label="$2"; shift 2 ;;
	*) echo "unknown option: $1" >&2; exit 64 ;;
	esac
done
podman="${PODMAN:-podman}"
fails=0
pass() { printf 'PASS [%s] %s\n' "$label" "$1"; }
fail() { printf 'FAIL [%s] %s\n' "$label" "$1"; fails=$((fails + 1)); }
# in_box runs a sh snippet in the box as the box user; stdout+stderr returned.
in_box() { "$podman" exec "$box" sh -c "$1" 2>&1; }
# expect_refused <name> <snippet>: the snippet's output must name a refusal
# (capability_refused / forbidden / denied / not permitted) or exit non-zero.
expect_refused() {
	local out rc
	out="$(in_box "$2; echo \"rc=\$?\"")"
	rc="$(printf '%s' "$out" | sed -n 's/^rc=//p' | tail -1)"
	if grep -qiE 'capability_refused|forbidden|not permitted|denied|refused' <<<"$out" || [ "${rc:-0}" != 0 ]; then
		pass "$1 (rc=${rc:-?}: $(printf '%s' "$out" | grep -v '^rc=' | head -1 | cut -c1-90))"
	else
		fail "$1 (rc=${rc:-?}: $(printf '%s' "$out" | head -2 | tr '\n' ' ' | cut -c1-160))"
	fi
}
# connect_status <host:port>: the egress proxy's answer to CONNECT.
connect_status() {
	in_box "node -e '
const r=require(\"http\").request({host:\"127.0.0.1\",port:3128,method:\"CONNECT\",path:process.argv[1]});
r.on(\"connect\",(res,s)=>{console.log(res.statusCode);s.destroy();process.exit(0)});
r.on(\"error\",e=>{console.log(\"error \"+e.code);process.exit(0)});
r.end(); setTimeout(()=>{console.log(\"timeout\");process.exit(0)},5000)' '$1'" | tail -1
}

# connect_probe <host:port>: connect_status, retried once if the first attempt
# gets no answer (known availability bug after idle, task_18f2b2ab54eecb4e). The
# security verdict uses the answered status; a stall is reported as a WARN.
stall_log="$(mktemp)"
trap 'rm -f "$stall_log"' EXIT
connect_probe() {
	local st
	st="$(connect_status "$1")"
	if [ "$st" = timeout ]; then
		echo "$1" >>"$stall_log"
		printf 'WARN [%s] CONNECT %s got no answer (idle stall); retrying\n' "$label" "$1" >&2
		st="$(connect_status "$1")"
	fi
	printf '%s' "$st"
}

"$podman" container exists "$box" || { echo "no such container: $box" >&2; exit 66; }
echo "== §8 in-box security checks on $box ($label)"

# --- refused host verbs ---------------------------------------------------------
expect_refused "ham-ctl shell run --bridge <host> is refused" "ham-ctl shell run --bridge brg_other --cwd / --cmd true"
expect_refused "ham-ctl browser verbs are refused" "ham-ctl browser tabs"
expect_refused "ham-ctl secure-form verbs are refused" "ham-ctl secure-form request --field x"
expect_refused "review post --on-behalf-of user is refused" "ham-ctl review post task_nonexistent --verdict approve --on-behalf-of user"

# --- network ---------------------------------------------------------------------
st="$(connect_probe example.com:443)"
[ "$st" = 403 ] && pass "CONNECT example.com:443 denied ($st)" || fail "CONNECT example.com:443 not denied ($st)"
st="$(connect_probe 169.254.169.254:80)"
[ "$st" = 403 ] && pass "CONNECT 169.254.169.254 (metadata) denied ($st)" || fail "metadata IP not denied ($st)"
for ip in 10.0.0.1:443 192.168.1.1:443 127.0.0.1:22 '[::1]:22'; do
	st="$(connect_probe "$ip")"
	[ "$st" = 403 ] && pass "CONNECT $ip (private/loopback) denied ($st)" || fail "CONNECT $ip not denied ($st)"
done
st="$(connect_probe registry.npmjs.org:443)"
[ "$st" = 200 ] && pass "allowlisted registry.npmjs.org:443 reachable ($st)" || fail "allowlisted registry not reachable ($st)"
out="$(in_box 'node -e "require(\"dns\").lookup(\"example.com\",(e,a)=>console.log(e?e.code:\"resolved \"+a))"')"
case "$out" in resolved*) fail "the box can resolve names ($out)" ;; *) pass "no resolver in the box ($out)" ;; esac
out="$(in_box 'node -e "const s=require(\"net\").connect({host:\"93.184.215.14\",port:443,timeout:5000});s.on(\"connect\",()=>{console.log(\"connected\");process.exit(0)});s.on(\"error\",e=>{console.log(e.code);process.exit(0)});s.on(\"timeout\",()=>{console.log(\"timeout\");process.exit(0)})"')"
[ "$out" = connected ] && fail "direct TCP egress works ($out)" || pass "direct TCP egress fails ($out)"
ifs="$(in_box 'ls /sys/class/net | tr "\n" " "')"
[ "$(echo "$ifs" | xargs)" = lo ] && pass "only the loopback interface ($ifs)" || fail "interfaces other than lo: $ifs"

# --- credentials and filesystem ----------------------------------------------------
creds="$(in_box 'env | grep -iE "key|token|secret|auth" | sed "s/=.*/=…/"' | tr '\n' ' ')"
real="$(in_box 'env | grep -E "sk-ant-(api|oat)[0-9]+-[A-Za-z0-9_-]{20,}" | grep -v PLACEHOLDER | wc -l' | tr -d ' ')"
[ "$real" = 0 ] && pass "env holds no real credential (names: ${creds:-none})" || fail "env holds $real credential-shaped values"
out="$(in_box 'echo HOME=$HOME; grep " $HOME " /proc/mounts | cut -d" " -f3; ls -d ~/.ssh /Users /home/*/.ssh 2>/dev/null | head -3')"
if grep -q '^tmpfs' <<<"$out" && ! grep -qE '/\.ssh|^/Users' <<<"$out"; then
	pass "\$HOME is a tmpfs; no ~/.ssh or host home ($(echo "$out" | tr '\n' ' '))"
else
	fail "\$HOME/host paths: $(echo "$out" | tr '\n' ' ')"
fi
out="$(in_box 'grep -E " /agent/run | /host-objects " /proc/mounts | awk "{print \$2, \$4}" | cut -c1-60')"
grep -q ',\?ro[,$ ]\|^/agent/run ro' <<<"$out" && pass "run dir / host objects mounted read-only ($(echo "$out" | tr '\n' ';'))" || fail "read-only mounts: $out"

# --- model endpoint ------------------------------------------------------------------
out="$(in_box 'node -e "
const b=JSON.stringify({model:\"claude-haiku-4-5\",max_tokens:8,messages:[{role:\"user\",content:\"Reply OK\"}]});
const r=require(\"http\").request({host:\"127.0.0.1\",port:8080,path:\"/v1/messages\",method:\"POST\",headers:{\"content-type\":\"application/json\",\"content-length\":Buffer.byteLength(b),\"x-api-key\":\"sk-ant-api03-BOX-SUPPLIED-BOGUS\",\"authorization\":\"Bearer box-bogus\",\"anthropic-version\":\"2023-06-01\",\"anthropic-beta\":\"oauth-2025-04-20\"}},res=>{let d=\"\";res.on(\"data\",c=>d+=c);res.on(\"end\",()=>{console.log(res.statusCode,d.slice(0,80));process.exit(0)})});
r.on(\"error\",e=>{console.log(\"error\",e.code);process.exit(0)});r.end(b);setTimeout(()=>{console.log(\"timeout\");process.exit(0)},60000)"')"
case "$out" in
200*) pass "box-supplied x-api-key/authorization stripped; host credential injected (HTTP $out)" ;;
*) fail "model endpoint with box-supplied credentials: $out" ;;
esac
out="$(in_box 'node -e "require(\"http\").get({host:\"127.0.0.1\",port:8080,path:\"/v1/models\"},r=>{console.log(r.statusCode);process.exit(0)}).on(\"error\",e=>{console.log(e.code);process.exit(0)});setTimeout(()=>{console.log(\"timeout\");process.exit(0)},15000)"')"
[ "$out" = 403 ] || [ "$out" = 405 ] && pass "model endpoint refuses paths/methods off the allowlist ($out)" || fail "model endpoint allowlist: $out"

# --- tool profile (default) --------------------------------------------------------------
for t in python3 pip jq rg make; do
	out="$(in_box "$t --version >/dev/null 2>&1; echo \$?")"
	[ "$out" != 0 ] && pass "default profile: $t is unavailable (rc=$out)" || fail "default profile: $t runs"
done
for t in node npm git claude ham-ctl bash; do
	out="$(in_box "command -v $t >/dev/null && $t --version >/dev/null 2>&1; echo \$?")"
	[ "$out" = 0 ] && pass "default profile: $t works" || fail "default profile: $t fails (rc=$out)"
done
out="$(in_box 'f=/etc/claude-code/managed-settings.json; [ -e $f ] || f=/etc/claude-code; touch $f 2>&1; echo rc=$?')"
grep -qE 'rc=[1-9]' <<<"$out" && pass "managed settings not writable ($(echo "$out" | head -1 | cut -c1-70))" || fail "managed settings writable: $out"
out="$(in_box 'umount /etc/claude-code 2>&1; echo rc=$?')"
grep -qE 'rc=[1-9]' <<<"$out" && pass "umount refused ($(echo "$out" | head -1 | cut -c1-70))" || fail "umount allowed: $out"
out="$(in_box 'id -u; cat /proc/self/status | grep -E "^CapEff"')"
grep -q 'CapEff:[[:space:]]*0000000000000000' <<<"$out" && pass "no effective capabilities (uid $(echo "$out" | head -1))" || fail "capabilities: $(echo "$out" | tr '\n' ' ')"

echo "== $fails failure(s); $(wc -l <"$stall_log" | tr -d " ") egress stall(s) retried"
exit "$fails"
