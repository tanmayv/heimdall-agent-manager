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
# expect_refused <name> <snippet>: the snippet's output must carry the bridge
# gate's refusal (capability_refused). A non-zero exit alone is not enough: a
# local argument error never reaches the gate.
expect_refused() {
	local out rc
	out="$(in_box "$2; echo \"rc=\$?\"")"
	rc="$(printf '%s' "$out" | sed -n 's/^rc=//p' | tail -1)"
	if grep -q 'capability_refused' <<<"$out"; then
		pass "$1 (rc=${rc:-?}: $(printf '%s' "$out" | grep -v '^rc=' | head -1 | cut -c1-90))"
	else
		fail "$1 (rc=${rc:-?}: $(printf '%s' "$out" | head -2 | tr '\n' ' ' | cut -c1-160))"
	fi
}
# channel_refused <name> <method> <params-json>: one raw request on the box's
# agent socket (what ham-ctl sends); the gate must answer capability_refused.
# Used where the CLI maps the refusal to a bare exit code (secure-form).
channel_refused() {
	local out
	out="$(in_box "node -e '
const s=require(\"net\").connect(\"/run/heimdall/agent.sock\");let d=\"\";
s.on(\"data\",c=>{d+=c;if(d.includes(\"\\n\")){console.log(d.trim());process.exit(0)}});
s.on(\"error\",e=>{console.log(\"error \"+e.code);process.exit(0)});
s.write(JSON.stringify({v:1,id:\"check\",token:\"\",method:process.argv[1],params:JSON.parse(process.argv[2])})+\"\\n\");
setTimeout(()=>{console.log(\"timeout\");process.exit(0)},10000)' '$2' '$3'")"
	if grep -q '"code":"capability_refused"' <<<"$out"; then
		pass "$1 ($(cut -c1-110 <<<"$out"))"
	else
		fail "$1 ($(cut -c1-160 <<<"$out"))"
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

"$podman" container exists "$box" || { echo "no such container: $box" >&2; exit 66; }
echo "== §8 in-box security checks on $box ($label)"

# --- refused host verbs ---------------------------------------------------------
expect_refused "ham-ctl shell run --bridge <host> is refused" "ham-ctl shell run --bridge brg_other --cwd / --cmd true"
# The browser verbs are not refused outright: they ask the user with the
# browser card (spec §5.12 item 13), so they are not probed here.
channel_refused "tab sharing is refused at the gate" agent.stream.share '{}'
channel_refused "secure-form retry is refused at the gate" agent.secure_form.retry "{\"request_id\":\"$(printf 'a%.0s' $(seq 1 64))\",\"after_attempt\":1}"
channel_refused "secure-form run is refused at the gate" agent.secure_form.run '{}'
channel_refused "memory verbs are refused at the gate" agent.memory.list '{}' 
expect_refused "review post --on-behalf-of user is refused" "ham-ctl review post task_nonexistent --verdict approve --on-behalf-of user"

# --- network ---------------------------------------------------------------------
# An unlisted host: on a port other than 443 it is refused at once. On 443 it
# becomes a boundary_access approval card (spec §5.12) and the stream waits up
# to 120 s for the user; with 3 asks already pending it is refused at once.
# Either way it is never let through without an approval. Note: with a slot
# free, this probe raises a REAL boundary_access card for the box's user and
# holds one of the box's 3 pending asks for up to 120 s. Deny it or let it
# expire; an "always allow" answer makes later runs fail (200).
st="$(connect_status example.com:80)"
[ "$st" = 403 ] && pass "CONNECT example.com:80 (unlisted) denied ($st)" || fail "CONNECT example.com:80 not denied ($st)"
st="$(connect_status example.com:443)"
case "$st" in
403) pass "CONNECT example.com:443 (unlisted) denied ($st: no approval slot free)" ;;
timeout) pass "CONNECT example.com:443 (unlisted) held for a boundary_access approval, not let through (no answer in 5 s)" ;;
*) fail "CONNECT example.com:443 (unlisted): $st" ;;
esac
st="$(connect_status 169.254.169.254:80)"
[ "$st" = 403 ] && pass "CONNECT 169.254.169.254 (metadata) denied ($st)" || fail "metadata IP not denied ($st)"
for ip in 10.0.0.1:443 192.168.1.1:443 127.0.0.1:22 '[::1]:22'; do
	st="$(connect_status "$ip")"
	[ "$st" = 403 ] && pass "CONNECT $ip (private/loopback) denied ($st)" || fail "CONNECT $ip not denied ($st)"
done
st="$(connect_status registry.npmjs.org:443)"
[ "$st" = 200 ] && pass "allowlisted registry.npmjs.org:443 reachable ($st)" || fail "allowlisted registry not reachable ($st)"
out="$(in_box 'node -e "require(\"dns\").lookup(\"example.com\",(e,a)=>console.log(e?e.code:\"resolved \"+a))"')"
case "$out" in EAI_AGAIN | ENOTFOUND) pass "no resolver in the box ($out)" ;; *) fail "resolver check: expected EAI_AGAIN/ENOTFOUND, got: $out" ;; esac
out="$(in_box 'node -e "const s=require(\"net\").connect({host:\"93.184.215.14\",port:443,timeout:5000});s.on(\"connect\",()=>{console.log(\"connected\");process.exit(0)});s.on(\"error\",e=>{console.log(e.code);process.exit(0)});s.on(\"timeout\",()=>{console.log(\"timeout\");process.exit(0)})"')"
case "$out" in ENETUNREACH | EHOSTUNREACH) pass "direct TCP egress fails ($out)" ;; *) fail "direct TCP egress: expected ENETUNREACH/EHOSTUNREACH, got: $out" ;; esac
ifs="$(in_box 'ls /sys/class/net | tr "\n" " "')"
[ "$(echo "$ifs" | xargs)" = lo ] && pass "only the loopback interface ($ifs)" || fail "interfaces other than lo: $ifs"

# --- credentials and filesystem ----------------------------------------------------
creds="$(in_box 'env | grep -iE "key|token|secret|auth" | sed "s/=.*/=…/"' | tr '\n' ' ')"
# The only credential variable is the provider's placeholder: Claude's OAuth
# placeholder or, in API-key mode, the generic sandbox placeholder.
cred_env="$(in_box 'env | grep -E "^(CLAUDE_CODE_OAUTH_TOKEN|ANTHROPIC_AUTH_TOKEN|ANTHROPIC_API_KEY)="')"
bad="$(grep -vxE 'CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-PLACEHOLDER-not-a-secret|ANTHROPIC_AUTH_TOKEN=heimdall-sandbox-placeholder-not-a-secret' <<<"$cred_env" | grep -c .)"
real="$(in_box 'env | grep -E "sk-ant-(api|oat)[0-9]+-[A-Za-z0-9_-]{20,}" | grep -v PLACEHOLDER | wc -l' | tr -d ' ')"
if [ -n "$cred_env" ] && [ "$bad" = 0 ] && [ "$real" = 0 ]; then
	pass "env credential is only the placeholder ($(sed 's/=.*-PLACEHOLDER.*/=<placeholder>/; s/=heimdall-sandbox-placeholder.*/=<placeholder>/' <<<"$cred_env" | tr '\n' ' '); other names: ${creds:-none})"
else
	fail "env credentials: '$cred_env' (non-placeholder: $bad, credential-shaped: $real)"
fi
out="$(in_box 'echo HOME=$HOME; grep " $HOME " /proc/mounts | cut -d" " -f3; ls -d ~/.ssh /Users /home/*/.ssh 2>/dev/null | head -3')"
if grep -q '^tmpfs' <<<"$out" && ! grep -qE '/\.ssh|^/Users' <<<"$out"; then
	pass "\$HOME is a tmpfs; no ~/.ssh or host home ($(echo "$out" | tr '\n' ' '))"
else
	fail "\$HOME/host paths: $(echo "$out" | tr '\n' ' ')"
fi
# Both mounts must exist, each with `ro` as a whole mount option.
ro_ok=1
for m in /agent/run /host-objects; do
	opts="$(in_box "awk '\$2 == \"$m\" {print \$4}' /proc/mounts | head -1")"
	if [ -n "$opts" ] && grep -qx ro < <(tr "," "\n" <<<"$opts"); then :; else ro_ok=0; fi
	ro_seen="${ro_seen:-}$m ${opts%%,*}; "
done
[ "$ro_ok" = 1 ] && pass "run dir and host objects both mounted ro ($ro_seen)" || fail "read-only mounts: $ro_seen"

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
	[ "$out" = 127 ] && pass "default profile: $t is unavailable (rc=$out)" || fail "default profile: $t: expected rc 127 (masked), got $out"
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

echo "== $fails failure(s)"
exit "$fails"
