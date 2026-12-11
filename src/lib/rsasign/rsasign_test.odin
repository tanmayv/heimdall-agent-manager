package rsasign

import "core:strings"
import "core:testing"

// A throwaway 1024-bit key; the expected signature was made with
// `openssl dgst -sha256 -sign` (PKCS#1 v1.5 is deterministic).
TEST_KEY :: `-----BEGIN RSA PRIVATE KEY-----
MIICWwIBAAKBgQC7xOsFXkg2wXHoZs3mCdlSl29sBsBQ/9yO0xwB9zjtoQ83ymX4
9S53s0gy/QcmE8ahZoNagSnYhR96EXdwDh8Fa4+hPtFfgzlSPPrIItw/kjxYV73N
suE4C7zwgB++XrXWWTNRAIsYma/F28uV3/PjaLUYAGjRN0Ik8M3V5svT2wIDAQAB
AoGAOPDUXIJk38X15wYV9maSMsudjGLXuzh8CAvY+HeiGd23obGNDtw7RS1m/Z9h
pZhlqdhOiQmWSQTFsNzPHXoKybIzAWCaiuM/vX0mXfR4myr20OAo8S+DvxiTcMdQ
2bAhy+dcDDnNt7amisIfg9RptxQhi3SUF+nD/q+9sXsJfPECQQD0/+nWlyt5zw4x
govRD6gpyc8lOcmPA7ckmPQllAW/sgXpTl4W7H+e4aWcbcNcPNOl24ykh7810UVV
94ee81cfAkEAxDMvBsucvMo4ixkUyhN+cyor83Ow+Td1JrBzPKqSTMnMCugfe7fg
afDCE+bndc8uf17K1evH93JCQIkN/ooXxQJAZU4oh+YMQRrf2JMNc03REC51bAQg
FvXHVee1FJDHa8OV9CnGeB4kizLswukUHeC891j4J9RFuWAmFmz69DvUqwJAOtLh
uZbYcl3q4AFwEzoPAnZVYROBruaqsCPdGQZHANDL5UU9EznJBdpSRedH5DFuzm9c
PxEHDjBqnrC4ymUaxQJAdxlzJ77ORbIJZOuiWqgqENY33eszYQnQ8o0VbNKz134V
JsIB3VelXgiMnq8RI31p2Qw8U0FfUPl3owLFJJpKnQ==
-----END RSA PRIVATE KEY-----`

@(test)
test_sign_rs256_matches_openssl :: proc(t: ^testing.T) {
	sig, ok := sign_rs256(TEST_KEY, transmute([]u8)string("header.payload"), context.temp_allocator)
	if !testing.expect(t, ok) do return
	testing.expect_value(t, base64url(sig, context.temp_allocator), "CrXCZMxbwZ-iJv_JeLnG1JCEI-VJXXHP7dfM84Y1t1HMjaO0GcANp9Fli0gGQK0Qnex1pkxkA9F70T4Ndy-yUEpY4xW8xg7S_pAy_XchrXfMhbg-qUZjP5lm8puA_DAodrlnuhQZhMbhJ_Rc7Cftpces2NobPz3VZSv6n2eZqYI")
	_, bad := sign_rs256("-----BEGIN RSA PRIVATE KEY-----\nnot a key\n-----END RSA PRIVATE KEY-----\n", transmute([]u8)string("x"), context.temp_allocator)
	testing.expect(t, !bad, "a broken key signs nothing")
	jwt, jok := jwt_rs256(TEST_KEY, `{"iss":"Iv1.test"}`, context.temp_allocator)
	testing.expect(t, jok && strings.count(jwt, ".") == 2 && strings.has_prefix(jwt, "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9."), jwt)
}
