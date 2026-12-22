package main

// Passwordless-vault test support for this package: deterministic device keys,
// canonical statements/wraps, signed requests, and the genesis + bridge-approval steps
// bridge enrollment now requires. Fixed key scalars, no randomness, no network.

import "core:crypto/ecdsa"
import "core:fmt"
import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"
import app "odin_test:hub/app"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import api_http "odin_test:hub/transport/http"
import vd "odin_test:hub/service/vault_directory"
import vault "odin_test:lib/vault"

Vt_Dev :: struct {
	priv:     ecdsa.Private_Key,
	sign_pub: string,
	ecdh_pub: string,
	id:       string,
	kind:     string,
}

VT_LABEL_B64 :: "VGVzdA" // "Test"
VT_COMMIT    :: "aabe8c0490f1e4d6754740170728a4ef286c80c1c2d180db826f956c3d9bd402"

@(private = "file")
vt_pub_hex :: proc(priv: ^ecdsa.Private_Key) -> string {
	pub: ecdsa.Public_Key
	ecdsa.public_key_set_priv(&pub, priv)
	raw: [65]byte
	ecdsa.public_key_bytes(&pub, raw[:])
	return vault.hex_encode_lower(raw[:], context.allocator)
}

// vt_make_dev derives a device from a fixed two-byte seed (distinct seeds, distinct keys).
vt_make_dev :: proc(seed: u16, kind := "browser") -> Vt_Dev {
	d := Vt_Dev{kind = kind}
	scalar: [32]byte
	scalar[0] = 0x21
	scalar[30] = byte(seed >> 8)
	scalar[31] = byte(seed)
	_ = ecdsa.private_key_set_bytes(&d.priv, .SECP256R1, scalar[:])
	d.sign_pub = vt_pub_hex(&d.priv)
	if kind != "bridge" {
		other: ecdsa.Private_Key
		scalar[1] = 0x33
		_ = ecdsa.private_key_set_bytes(&other, .SECP256R1, scalar[:])
		d.ecdh_pub = vt_pub_hex(&other)
	}
	d.id, _ = vault.device_id_from_sign_pub(d.sign_pub)
	return d
}

vt_sign :: proc(d: ^Vt_Dev, msg: string) -> string {
	sig, _ := vault.sign_p256(&d.priv, transmute([]byte)msg)
	text, _ := vault.signature_object(&sig)
	return text
}

// seq is the log slot the op takes (version + 1; "1" for genesis; "" for register),
// prev the current head hash.
vt_statement :: proc(type, user_id: string, issuer, subject: ^Vt_Dev, seq, epoch: string, wrap_sha := "", prev := "") -> string {
	st := vault.Statement{type = type, user_id = user_id, seq = seq, prev_hash = prev, issuer_device_id = issuer.id, issued_at_ms = "1792404000000", epoch = epoch, wrap_sha256 = wrap_sha}
	if subject != nil {
		st.subject_device_id = subject.id
		st.subject_kind = subject.kind
		st.subject_sign_pub = subject.sign_pub
		st.subject_ecdh_pub = subject.ecdh_pub
		st.subject_sign_alg = vault.SIGN_ALG_ECDSA_P256_SHA256
		st.subject_wrap_alg = "" if subject.kind == "bridge" else vault.WRAP_ALG_ECDH_P256_HKDF_AES
		st.subject_label_b64 = VT_LABEL_B64
	}
	if type != "register" do st.epoch_commit = VT_COMMIT
	text, _ := vault.statement_canonical(&st)
	return text
}

@(private = "file")
vt_wrap :: proc(signer, recipient: ^Vt_Dev, version, epoch: u64) -> vault.Keyring_Wrap {
	return vault.Keyring_Wrap{
		alg = vault.WRAP_ALG_ECDH_P256_HKDF_AES, recipient_device_id = recipient.id,
		directory_version = version, current_epoch = u32(epoch),
		ephemeral_public_key = recipient.ecdh_pub, iv = "bc20a2fb46127e3a719bdb68",
		ciphertext = "00112233445566778899aabbccddeeff00112233", wrapped_by_device_id = signer.id,
	}
}

// vt_wrap_json renders a signed wrap (dummy ciphertext: the hub never opens wraps).
vt_wrap_json :: proc(user_id: string, signer, recipient: ^Vt_Dev, version, epoch: u64) -> string {
	w := vt_wrap(signer, recipient, version, epoch)
	stmt, _ := vault.wrap_statement(&w, user_id)
	text, _ := vault.wrap_signed_json(&w, vt_sign(signer, stmt))
	return text
}

// vt_wrap_sha is the wrap_sha256 an approval statement names for vt_wrap_json's wrap.
vt_wrap_sha :: proc(signer, recipient: ^Vt_Dev, version, epoch: u64) -> string {
	w := vt_wrap(signer, recipient, version, epoch)
	digest: [32]byte
	_ = vault.wrap_sha256(&w, digest[:])
	return vault.hex_encode_lower(digest[:])
}

vt_user_id :: proc(graph: ^app.App_Graph, headers: []contracts.HTTP_Header) -> string {
	me := api_http.router_dispatch(&graph.router, api_http.Request{method = "GET", path = "/api/v1/me", request_id = "req_vt_me", remote_addr = "127.0.0.1", headers = headers})
	return device_test_json_string(me.body, "user_id")
}

vt_genesis_body :: proc(user_id: string, root: ^Vt_Dev) -> string {
	g := vt_statement("genesis", user_id, root, root, "1", "1")
	return strings.concatenate({`{"genesis_statement":"`, vt_escape(g), `","signature":`, vt_sign(root, g), `,"wrap":`, vt_wrap_json(user_id, root, root, 1, 1), "}"})
}

// vt_escape turns the statement's newlines into JSON escapes.
vt_escape :: proc(s: string) -> string {
	out, _ := strings.replace_all(s, "\n", `\n`)
	return out
}

vt_signed_headers :: proc(base: []contracts.HTTP_Header, dev: ^Vt_Dev, user_id, method, path, body, nonce: string, ts_ms: i64) -> []contracts.HTTP_Header {
	ts := fmt.aprintf("%d", ts_ms)
	msg := vd.request_canonical(method, path, user_id, ts, nonce, body)
	out := make([dynamic]contracts.HTTP_Header)
	for h in base do append(&out, h)
	append(&out, contracts.HTTP_Header{name = "X-Heimdall-Device-Id", value = dev.id})
	append(&out, contracts.HTTP_Header{name = "X-Heimdall-Device-Ts", value = ts})
	append(&out, contracts.HTTP_Header{name = "X-Heimdall-Device-Nonce", value = nonce})
	append(&out, contracts.HTTP_Header{name = "X-Heimdall-Device-Sig", value = vt_sign(dev, msg)})
	return out[:]
}

// The root device every enrollment helper approves bridges with.
VT_ROOT_SEED :: 1
@(private = "file")
vt_bridge_seed: u32 = 1000

// vt_ensure_vault makes sure the account behind `headers` has a directory (the root
// is vt_make_dev(root_seed)) and returns its user id and current version. A second
// account needs its own root_seed: vault device ids are unique across accounts.
vt_ensure_vault :: proc(graph: ^app.App_Graph, headers: []contracts.HTTP_Header, root_seed: u16 = VT_ROOT_SEED) -> (user_id: string, version: i64, ok: bool) {
	user_id = vt_user_id(graph, headers)
	if user_id == "" do return "", 0, false
	root := vt_make_dev(root_seed)
	view, err := vd.get_directory(&graph.vault_directory, user_id)
	if err.code == .None do return user_id, view.directory.version, true
	res := api_http.router_dispatch(&graph.router, api_http.Request{
		method = "POST", path = "/api/v1/vault/directory/genesis", body = vt_genesis_body(user_id, &root),
		request_id = "req_vt_genesis", remote_addr = "127.0.0.1", headers = headers,
	})
	if res.status != 201 do return "", 0, false
	return user_id, 1, true
}

// vt_enroll_proof is the bridge identity's proof of possession for /device/authorize.
vt_enroll_proof :: proc(br: ^Vt_Dev, ecdh_pub, code_challenge: string) -> string {
	msg, _ := vault.bridge_enroll_proof_canonical(ecdh_pub, code_challenge)
	return vt_sign(br, msg)
}

// vt_bridge_approval returns a fresh bridge identity and the `vault_approval` JSON
// object the root (vt_make_dev(root_seed)) signs for it.
vt_bridge_approval :: proc(graph: ^app.App_Graph, user_id: string, version: i64, root_seed: u16 = VT_ROOT_SEED) -> (br: Vt_Dev, approval_json: string) {
	seed := sync.atomic_add(&vt_bridge_seed, 1)
	br = vt_make_dev(u16(seed), "bridge")
	root := vt_make_dev(root_seed)
	view, _ := vd.get_directory(&graph.vault_directory, user_id)
	st := vt_statement("approve", user_id, &root, &br, fmt.tprintf("%d", version + 1), "1", prev = view.directory.head_hash)
	return br, strings.concatenate({`{"expected_version":`, fmt.tprintf("%d", version), `,"statement":"`, vt_escape(st), `","signature":`, vt_sign(&root, st), "}"})
}

// vt_remote_bridge_approval is vt_bridge_approval for a REMOTE bridge (C11.3/C11.4):
// the identity's ecdh_pub is its persistent wrap key, and the approval carries a
// standing keyring wrap to it at the version it creates (dummy ciphertext).
vt_remote_bridge_approval :: proc(graph: ^app.App_Graph, user_id: string, version: i64, root_seed: u16 = VT_ROOT_SEED) -> (br: Vt_Dev, approval_json: string) {
	seed := sync.atomic_add(&vt_bridge_seed, 1)
	br = vt_make_dev(u16(seed) + 0x4000, "remote_bridge")
	root := vt_make_dev(root_seed)
	view, _ := vd.get_directory(&graph.vault_directory, user_id)
	epoch := u64(view.directory.current_epoch)
	sha := vt_wrap_sha(&root, &br, u64(version + 1), epoch)
	st := vt_statement("approve", user_id, &root, &br, fmt.tprintf("%d", version + 1), fmt.tprintf("%d", epoch), wrap_sha = sha, prev = view.directory.head_hash)
	wrap := vt_wrap_json(user_id, &root, &br, u64(version + 1), epoch)
	return br, strings.concatenate({`{"expected_version":`, fmt.tprintf("%d", version), `,"statement":"`, vt_escape(st), `","signature":`, vt_sign(&root, st), `,"wrap":`, wrap, "}"})
}

// vt_lookup stands in for a 64-hex pairing value a device derives from its code.
vt_lookup :: proc(tag: string) -> string {
	return vault.log_entry_hash(strings.concatenate({"vt-pair|", tag}, context.temp_allocator), context.temp_allocator)
}

VT_RECOVERY_BLOB :: `{"v":1,"alg":"bip39-hkdf-sha256-aes256gcm","iv":"bc20a2fb46127e3a719bdb68","ciphertext":"00112233445566778899aabbccddeeff00112233"}`

// vt_recovery_dev is the account's recovery key in these tests (distinct per root).
vt_recovery_dev :: proc(root_seed: u16 = VT_ROOT_SEED) -> Vt_Dev {
	return vt_make_dev(root_seed + 0x2000, "recovery")
}

// vt_ensure_recovery gives the account (root vt_make_dev(root_seed)) an approved
// recovery key wrapped at the current epoch, which a remote bridge's approval commit and
// Enable require (C6.1, REQ-CLD-13). Idempotent; returns the directory version after it.
vt_ensure_recovery :: proc(graph: ^app.App_Graph, user_id: string, root_seed: u16 = VT_ROOT_SEED) -> (version: i64, ok: bool) {
	rk := vt_recovery_dev(root_seed)
	root := vt_make_dev(root_seed)
	view, err := vd.get_directory(&graph.vault_directory, user_id)
	if err.code != .None do return 0, false
	devices, derr := iface.vault_list_devices(graph.vault_directory.repo, user_id)
	if derr.code != .None do return 0, false
	signer: domain.Vault_Device
	for d in devices {
		if d.device_id == rk.id && d.status == .Approved do return view.directory.version, true
		if d.device_id == root.id do signer = d
	}
	version = view.directory.version
	epoch := u64(view.directory.current_epoch)
	w := vt_wrap(&root, &rk, u64(version + 1), epoch)
	wstmt, _ := vault.wrap_statement(&w, user_id)
	st := vt_statement("approve", user_id, &root, &rk, fmt.tprintf("%d", version + 1), fmt.tprintf("%d", epoch), wrap_sha = vt_wrap_sha(&root, &rk, u64(version + 1), epoch), prev = view.directory.head_hash)
	v, _, aerr := vd.add_recovery(&graph.vault_directory, vd.Recovery_Input{
		user_id = user_id, expected_version = version, statement = st, signature = vt_sign(&root, st),
		wrap = vd.Wrap_Input{wrap = w, signature = vt_sign(&root, wstmt)}, recovery_blob = VT_RECOVERY_BLOB, signer = signer,
	})
	return v, aerr.code == .None
}
