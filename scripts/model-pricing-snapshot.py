#!/usr/bin/env python3
"""Trim LiteLLM's model_prices_and_context_window.json into the bridge's bundled
pricing snapshot (src/bridge/model_pricing.json).

Keeps the first-party Anthropic and OpenAI chat/responses models and only the
per-token fields the bridge prices with (src/bridge/model_pricing.odin), in
LiteLLM's own schema so the bridge parses the snapshot, a refreshed copy and
the user override file with one loader.

Usage:
  curl -sSfL -o litellm.json https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json
  python3 -I scripts/model-pricing-snapshot.py litellm.json > src/bridge/model_pricing.json
"""

import json
import sys

PROVIDERS = {"anthropic", "openai"}
MODES = {"chat", "responses"}
FIELDS = (
    "litellm_provider",
    "mode",
    "input_cost_per_token",
    "output_cost_per_token",
    "cache_read_input_token_cost",
    "cache_creation_input_token_cost",
    "cache_creation_input_token_cost_above_1hr",
)


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    with open(sys.argv[1], encoding="utf-8") as f:
        doc = json.load(f)
    out = {}
    for name, entry in doc.items():
        if not isinstance(entry, dict) or "/" in name:
            continue
        if entry.get("litellm_provider") not in PROVIDERS or entry.get("mode") not in MODES:
            continue
        if not isinstance(entry.get("input_cost_per_token"), (int, float)):
            continue
        if not isinstance(entry.get("output_cost_per_token"), (int, float)):
            continue
        out[name] = {k: entry[k] for k in FIELDS if entry.get(k) is not None}
    json.dump(dict(sorted(out.items())), sys.stdout, indent="\t", sort_keys=False)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
