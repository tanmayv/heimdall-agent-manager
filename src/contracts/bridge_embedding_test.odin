package contracts

import "core:testing"

@(test)
test_embedding_registry_accepts_only_matching_pinned_models :: proc(t: ^testing.T) {
	for tier in ([]string{"small", "medium", "large"}) {
		cfg, model, ok := bridge_embedding_selection({tier = tier})
		if !testing.expect(t, ok) do continue
		testing.expect(t, cfg.model == model.id && model.bytes > 0 && model.dims > 0 &&
			len(model.revision) == 40 && len(model.sha256) == 64 &&
			model.license != "" && model.quantization != "")
		_, _, matches := bridge_embedding_selection(cfg)
		testing.expect(t, matches)
	}
	for body in ([]string{
		`{"tier":"small","model":"bge-base-en-v1.5","idle_only":false}`,
		`{"tier":"small","model":"/tmp/custom.gguf","idle_only":false}`,
		`{"tier":"none","model":"bge-small-en-v1.5","idle_only":false}`,
		`{"tier":"small","model":null,"idle_only":false}`,
		`{"tier":"small","idle_only":"false"}`,
		`{"tier":"small"}`,
		`{"tier":"small","idle_only":true,"url":"alternate"}`,
	}) {
		_, allowed := bridge_embedding_parse(body)
		testing.expectf(t, !allowed, "must reject %s", body)
	}
	cfg, ok := bridge_embedding_parse(`{"tier":"small","idle_only":true}`)
	testing.expect(t, ok && cfg.model == "bge-small-en-v1.5" && cfg.idle_only)
}
