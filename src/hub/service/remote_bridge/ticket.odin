// Enrol tickets (C6.1; plan docs/plans/c6-settings-onboarding-increments.md §3.1). The
// hub signs a one-time ticket that the owner's browser hands to the Worker with the
// pairing code S (POST <Worker>/v1/enrol). The Worker verifies it
// (deploy/cloudflare/src/core/ticket.ts; shared fixture
// deploy/cloudflare/test/fixtures/enrol_ticket.json):
//
//   wire form   <b64url(payload JSON)>.<b64url(signature)>
//   signature   ECDSA P-256 / SHA-256, raw r||s (64 bytes), over the UTF-8 bytes of
//               TICKET_DOMAIN + "." + <b64url(payload JSON)>
//   payload     {"v":1,"aud":<Worker origin>,"owner":<owner>,"bridge_slot":"default",
//                "exp":<unix s, now + 9 min>,"nonce":<32 chars [A-Za-z0-9_-]>}
//
// The signing key is the hub's P-256 private key, PKCS#8 PEM, read from the file named
// by HEIMDALL_REMOTE_TICKET_KEY_FILE (never the database, never logged). The audience
// is the origin of HEIMDALL_REMOTE_WORKER_URL, which must be the Worker's
// WORKER_ORIGIN. Its public key (HUB_TICKET_PUBLIC_KEY on the Worker) is the raw
// uncompressed point, base64url: public_key below. Rotation: deploy/cloudflare/README.md.
package remote_bridge

import "core:crypto/ecdsa"
import "core:encoding/base64"
import "core:strconv"
import "core:strings"
import os_random "odin_test:lib/os_random"

TICKET_DOMAIN :: "heimdall-enrol-ticket-v1"
// The Worker refuses a ticket whose exp is more than TICKET_MAX_AHEAD_S (600 s) ahead
// of ITS clock, so a hub clock even a second ahead would make a 600 s ticket invalid on
// arrival. 9 minutes leaves a minute for clock skew.
TICKET_TTL_S :: 540
TICKET_BRIDGE_SLOT :: "default"
TICKET_NONCE_BYTES :: 24 // 32 base64url characters (the Worker allows 16..64)

Ticket_Signer :: struct {
	configured: bool,
	priv:       ecdsa.Private_Key,
	audience:   string, // the Worker's origin (heap)
	public_key: string, // b64url of the raw uncompressed point (heap); not a secret
}

Ticket :: struct {
	ticket: string, // the wire form (temp); a bearer credential for one enrolment: never logged
	nonce:  string, // temp
	exp:    i64,    // unix seconds
}

// ticket_signer_init configures s from the PEM (PKCS#8, P-256) and the Worker URL. An
// empty PEM leaves it unconfigured (Enable answers not_configured). A PEM that is not
// a P-256 PKCS#8 private key is a configuration error (ok = false): the hub refuses to
// start. The message names the setting only, never key material. Without a usable
// Worker URL there is no audience, so the signer stays unconfigured.
ticket_signer_init :: proc(s: ^Ticket_Signer, pem, worker_url: string) -> (ok: bool, msg: string) {
	s^ = {}
	if strings.trim_space(pem) == "" do return true, ""
	der, der_ok := pem_pkcs8_der(pem)
	if !der_ok do return false, "HEIMDALL_REMOTE_TICKET_KEY_FILE must hold a PKCS#8 PEM private key (-----BEGIN PRIVATE KEY-----)"
	defer {for &b in der do b = 0; delete(der, context.temp_allocator)}
	d, d_ok := pkcs8_p256_scalar(der)
	if !d_ok do return false, "HEIMDALL_REMOTE_TICKET_KEY_FILE must hold a P-256 (prime256v1) EC private key in PKCS#8 form"
	if !ecdsa.private_key_set_bytes(&s.priv, .SECP256R1, d) do return false, "HEIMDALL_REMOTE_TICKET_KEY_FILE holds an invalid P-256 private key"
	pub: ecdsa.Public_Key
	ecdsa.public_key_set_priv(&pub, &s.priv)
	raw: [65]byte
	ecdsa.public_key_bytes(&pub, raw[:])
	ecdsa.public_key_clear(&pub)
	s.public_key = b64url_encode(raw[:], context.allocator)
	if aud, aud_ok := worker_origin(worker_url); aud_ok {
		s.audience = strings.clone(aud)
		s.configured = true
	}
	return true, ""
}

ticket_signer_destroy :: proc(s: ^Ticket_Signer) {
	ecdsa.private_key_clear(&s.priv)
	delete(s.audience)
	delete(s.public_key)
	s^ = {}
}

// mint_ticket signs a one-time enrol ticket for owner, valid until now_s + TICKET_TTL_S.
mint_ticket :: proc(s: ^Ticket_Signer, owner: string, now_s: i64) -> (Ticket, bool) {
	if s == nil || !s.configured || !valid_worker_owner(owner) || now_s <= 0 do return {}, false
	raw: [TICKET_NONCE_BYTES]byte
	if !os_random.fill(raw[:]) do return {}, false
	nonce := b64url_encode(raw[:], context.temp_allocator)
	exp := now_s + TICKET_TTL_S
	buf: [24]byte
	payload := strings.concatenate({
		`{"v":1,"aud":"`, s.audience, `","owner":"`, owner, `","bridge_slot":"`, TICKET_BRIDGE_SLOT,
		`","exp":`, strconv.write_int(buf[:], exp, 10), `,"nonce":"`, nonce, `"}`,
	}, context.temp_allocator)
	p64 := b64url_encode(transmute([]byte)payload, context.temp_allocator)
	msg := strings.concatenate({TICKET_DOMAIN, ".", p64}, context.temp_allocator)
	sig: [64]byte
	if !ecdsa.sign_raw(&s.priv, .SHA256, transmute([]byte)msg, sig[:], deterministic = true) do return {}, false
	return Ticket{ticket = strings.concatenate({p64, ".", b64url_encode(sig[:], context.temp_allocator)}, context.temp_allocator), nonce = nonce, exp = exp}, true
}

// worker_origin is the origin (scheme://host[:port], lower-case) of the Worker URL: the
// ticket audience. Only https, or http to a loopback host (as the Worker client).
@(private)
worker_origin :: proc(url: string) -> (string, bool) {
	u := strings.trim_space(url)
	scheme := ""
	switch {
	case strings.has_prefix(u, "https://"): scheme = "https://"
	case strings.has_prefix(u, "http://"):  scheme = "http://"
	case: return "", false
	}
	rest := u[len(scheme):]
	if i := strings.index_any(rest, "/?#"); i >= 0 do rest = rest[:i]
	if rest == "" do return "", false
	if scheme == "http://" && !loopback_host(rest) do return "", false
	for c in transmute([]u8)rest {
		switch c {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '.', '-', ':', '[', ']':
		case: return "", false
		}
	}
	return strings.to_lower(strings.concatenate({scheme, rest}, context.temp_allocator), context.temp_allocator), true
}

// b64url_encode: unpadded base64url (RFC 4648 §5).
b64url_encode :: proc(data: []byte, allocator := context.temp_allocator) -> string {
	enc := base64.encode(data, base64.ENC_URL_TABLE, context.temp_allocator)
	return strings.clone(strings.trim_right(enc, "="), allocator)
}

// pem_pkcs8_der returns the DER inside a "PRIVATE KEY" PEM block (temp; the caller
// zeroes it). Only the PKCS#8 label is accepted.
@(private = "file")
pem_pkcs8_der :: proc(pem: string) -> ([]byte, bool) {
	BEGIN :: "-----BEGIN PRIVATE KEY-----"
	END :: "-----END PRIVATE KEY-----"
	text := strings.trim_space(pem)
	if !strings.has_prefix(text, BEGIN) do return nil, false
	end := strings.index(text, END)
	if end < 0 do return nil, false
	body := text[len(BEGIN):end]
	clean := strings.builder_make(context.temp_allocator)
	defer {for &b in clean.buf do b = 0}
	for c in transmute([]u8)body {
		switch c {
		case ' ', '\t', '\r', '\n':
		case: strings.write_byte(&clean, c)
		}
	}
	der, err := base64.decode(strings.to_string(clean), base64.DEC_TABLE, allocator = context.temp_allocator)
	if err != nil || len(der) == 0 do return nil, false
	return der, true
}

// DER reading: one TLV at data[pos:], short or long (1..2 byte) length form.
@(private = "file")
der_tlv :: proc(data: []byte, pos: int) -> (tag: byte, value: []byte, next: int, ok: bool) {
	if pos + 2 > len(data) do return
	tag = data[pos]
	n := int(data[pos + 1])
	at := pos + 2
	if n & 0x80 != 0 {
		count := n & 0x7f
		if count < 1 || count > 2 || at + count > len(data) do return
		n = 0
		for i in 0 ..< count do n = n << 8 | int(data[at + i])
		at += count
	}
	if at + n > len(data) do return
	return tag, data[at:at + n], at + n, true
}

// OIDs 1.2.840.10045.2.1 (id-ecPublicKey) and 1.2.840.10045.3.1.7 (prime256v1).
@(private = "file")
OID_EC_PUBLIC_KEY := []byte{0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01}
@(private = "file")
OID_PRIME256V1 := []byte{0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07}

@(private = "file")
bytes_equal :: proc(a, b: []byte) -> bool {
	if len(a) != len(b) do return false
	for i in 0 ..< len(a) do if a[i] != b[i] do return false
	return true
}

// pkcs8_p256_scalar extracts the 32-byte private scalar from a PKCS#8 PrivateKeyInfo
// (RFC 5208) holding an RFC 5915 ECPrivateKey on prime256v1:
//   SEQUENCE { INTEGER 0, SEQUENCE { OID ecPublicKey, OID prime256v1 },
//              OCTET STRING { SEQUENCE { INTEGER 1, OCTET STRING d(32), [0]?, [1]? } } }
@(private = "file")
pkcs8_p256_scalar :: proc(der: []byte) -> ([]byte, bool) {
	tag, top, end, ok := der_tlv(der, 0)
	if !ok || tag != 0x30 || end != len(der) do return nil, false
	t: byte
	v: []byte
	pos := 0
	if t, v, pos, ok = der_tlv(top, pos); !ok || t != 0x02 || len(v) != 1 || v[0] != 0 do return nil, false
	alg: []byte
	if t, alg, pos, ok = der_tlv(top, pos); !ok || t != 0x30 do return nil, false
	ap := 0
	if t, v, ap, ok = der_tlv(alg, ap); !ok || t != 0x06 || !bytes_equal(v, OID_EC_PUBLIC_KEY) do return nil, false
	if t, v, ap, ok = der_tlv(alg, ap); !ok || t != 0x06 || !bytes_equal(v, OID_PRIME256V1) do return nil, false
	if ap != len(alg) do return nil, false
	inner: []byte
	if t, inner, pos, ok = der_tlv(top, pos); !ok || t != 0x04 do return nil, false
	ec: []byte
	ip := 0
	if t, ec, ip, ok = der_tlv(inner, 0); !ok || t != 0x30 || ip != len(inner) do return nil, false
	ep := 0
	if t, v, ep, ok = der_tlv(ec, ep); !ok || t != 0x02 || len(v) != 1 || v[0] != 1 do return nil, false
	d: []byte
	if t, d, ep, ok = der_tlv(ec, ep); !ok || t != 0x04 || len(d) != 32 do return nil, false
	return d, true
}
