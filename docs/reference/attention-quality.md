# Attention card quality

The private Hub metrics listener reports light card presentations, so a weekly
trend can be checked without recording any headline, argument, or identifier.
Use `increase(heimdall_attention_quality_card_samples_total[7d])` grouped by
the existing `check` label.

- `served` counts projected cards returned on light pages. Refreshes repeat
  samples. A page fenced for restart does not contribute.
- `internal_reference` counts compact ask headlines, gist, and displayed
  option/link labels containing a Hub ID or commit hash. Opaque route references
  and vaulted names are not inspected, nor is an ask body: the hub refuses one
  with a Hub ID or commit hash when it is submitted.
- `over_length_gist` counts compact asks exceeding three gist lines or 120
  Unicode code points per line.
- `questions` counts answer cards. Divide `requires_typing` by `questions` to
  get the share without a button answer in the Release 1 projection. Ticket
  answers require typing in Release 1. A chat button must also pass the client's
  canonical freshness and vault checks, which this Hub-side estimate cannot see.

These counts describe opportunities to improve the card text and choices. They
are not unique cards or a measure of what a user actually typed.
