# Bridge speech core

- `Provider` takes a bridge-resolved URL and bridge-opened secrets. Keep that
  URL scoped to one request when the location is an app. Do not persist the port
  or dial the Hub's projected port.
- `stt_open/write/finish/destroy` buffer a file utterance, or call `transcribe`
  with an existing WAV or Ogg/Opus buffer. Empty or auto language sends no hint.
  An auto-language probe can request verbose metadata, then feed the detected
  language and cumulative speech time into `language_observe`.
- `speak` returns buffered PCM16/24 kHz or Ogg/Opus. With a consumer it calls back
  synchronously on the calling thread with borrowed chunks, aligned to whole
  samples for PCM. Use a turn-owned atomic flag with `cancel` to stop STT or TTS.
  Consume or copy result buffers before resetting the request's temp allocator.
- Use `filter_lines` across Markdown line batches, `next_sentence` on speakable
  text, and a turn-local `Grouper` with the caller's monotonic clock. Schedule
  `group_flush_due` at the deadline even when no more sentences are arriving.
  Voice notes can use `speakable(text, note = true)` for the reply cap and tail.
- Take a `Queue` slot around each engine operation and release it on every
  outcome. Live jobs precede waiting notes. They do not interrupt a transfer
  already in progress. Voice notes time out after 60 seconds of queueing.
  Feed adapter meters into the caller's voice usage counters.
