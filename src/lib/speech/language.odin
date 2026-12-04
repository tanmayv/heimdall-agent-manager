package speech

import "core:strings"
import "core:time"

LANGUAGE_LOCK_AFTER :: 2700 * time.Millisecond

stt_language :: proc(requested, provider: string) -> string {
	lang := provider if requested == "" else requested
	return "" if lang == "auto" else lang
}

Language_Policy :: struct {
	pinned, locked: string,
}

// Auto starts without a hint. The call supplies cumulative real speech time,
// not the elapsed time including silence. The selected language stays stable.
language_observe :: proc(policy: ^Language_Policy, detected: string, speech: time.Duration) -> string {
	if p := stt_language(policy.pinned, "auto"); p != "" do return p
	if policy.locked == "" && speech >= LANGUAGE_LOCK_AFTER && detected != "" && detected != "auto" {
		policy.locked = detected
	}
	return policy.locked
}

language_voice :: proc(by_language: map[string]string, language, fallback: string) -> string {
	for key, voice in by_language do if strings.equal_fold(key, language) do return voice
	if dash := strings.index_byte(language, '-'); dash >= 0 {
		for key, voice in by_language do if strings.equal_fold(key, language[:dash]) do return voice
	}
	return fallback
}
