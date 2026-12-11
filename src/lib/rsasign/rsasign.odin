package rsasign

// RS256 signing (RSASSA-PKCS1-v1_5 with SHA-256) through the libcrypto the
// hub already links for NATS. Used for GitHub App JWTs: the app's private key
// signs a short-lived token that GitHub exchanges for an installation token.

import "core:c"
import "core:encoding/base64"
import "core:strings"

when ODIN_OS == .Windows {
	foreign import crypto "system:crypto.lib"
} else {
	foreign import crypto "system:crypto"
}

@(default_calling_convention = "c")
foreign crypto {
	BIO_new_mem_buf :: proc(buf: rawptr, len: c.int) -> rawptr ---
	BIO_free :: proc(b: rawptr) -> c.int ---
	PEM_read_bio_PrivateKey :: proc(bp: rawptr, x: rawptr, cb: rawptr, u: rawptr) -> rawptr ---
	EVP_PKEY_free :: proc(pkey: rawptr) ---
	EVP_MD_CTX_new :: proc() -> rawptr ---
	EVP_MD_CTX_free :: proc(ctx: rawptr) ---
	EVP_sha256 :: proc() -> rawptr ---
	EVP_DigestSignInit :: proc(ctx: rawptr, pctx: rawptr, md: rawptr, e: rawptr, pkey: rawptr) -> c.int ---
	EVP_DigestSign :: proc(ctx: rawptr, sig: [^]u8, siglen: ^c.size_t, tbs: [^]u8, tbslen: c.size_t) -> c.int ---
}

MAX_SIGNATURE :: 1024 // up to an 8192-bit key

// sign_rs256 signs data with a PEM private key (PKCS#1 or PKCS#8).
sign_rs256 :: proc(pem: string, data: []u8, allocator := context.allocator) -> ([]u8, bool) {
	if pem == "" || len(pem) > 64 * 1024 do return nil, false
	bio := BIO_new_mem_buf(raw_data(pem), c.int(len(pem)))
	if bio == nil do return nil, false
	defer BIO_free(bio)
	key := PEM_read_bio_PrivateKey(bio, nil, nil, nil)
	if key == nil do return nil, false
	defer EVP_PKEY_free(key)
	ctx := EVP_MD_CTX_new()
	if ctx == nil do return nil, false
	defer EVP_MD_CTX_free(ctx)
	if EVP_DigestSignInit(ctx, nil, EVP_sha256(), nil, key) != 1 do return nil, false
	buf: [MAX_SIGNATURE]u8
	n := c.size_t(len(buf))
	if EVP_DigestSign(ctx, &buf[0], &n, raw_data(data), c.size_t(len(data))) != 1 || n == 0 || n > len(buf) do return nil, false
	out := make([]u8, int(n), allocator)
	copy(out, buf[:n])
	return out, true
}

// base64url without padding (JWT). Pure.
base64url :: proc(data: []u8, allocator := context.allocator) -> string {
	std, _ := base64.encode(data, allocator = context.temp_allocator)
	s, _ := strings.replace_all(std, "+", "-", context.temp_allocator)
	s, _ = strings.replace_all(s, "/", "_", context.temp_allocator)
	return strings.clone(strings.trim_right(s, "="), allocator)
}

// jwt_rs256 signs a compact JWT from its JSON claims.
jwt_rs256 :: proc(pem, claims_json: string, allocator := context.allocator) -> (string, bool) {
	header := base64url(transmute([]u8)string(`{"alg":"RS256","typ":"JWT"}`), context.temp_allocator)
	payload := base64url(transmute([]u8)claims_json, context.temp_allocator)
	signing := strings.concatenate({header, ".", payload}, context.temp_allocator)
	sig, ok := sign_rs256(pem, transmute([]u8)signing, context.temp_allocator)
	if !ok do return "", false
	return strings.concatenate({signing, ".", base64url(sig, context.temp_allocator)}, allocator), true
}
