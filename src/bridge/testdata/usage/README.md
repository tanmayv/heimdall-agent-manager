Usage transcript fixtures (usage_transcript_cursor_test.odin, extension_usage_ledger_test.odin).

- claude_blocks.jsonl: one message (msg_A) written as three content-block
  entries that repeat its usage (output grows 5 -> 40), a sidechain entry, a
  <synthetic> entry and a second message (msg_B).
- codex_resume_history.jsonl + codex_resume_after.jsonl: a Codex rollout and
  what `codex resume` appends to the SAME file. Shape and figures mirror a real
  rollout captured on 2026-12-08 (13772 -> 478030, resume after ~9 h, then
  506671 = 478030 + last 28641): total_token_usage continues from the earlier
  totals after a resume, and the resume re-emits the unchanged total once.
