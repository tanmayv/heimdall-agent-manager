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

## Deepgram-compatible live STT

Choose **Deepgram-compatible streaming** in Voice settings. Deepgram Cloud
uses `https://api.deepgram.com`, base path `/v1`, and **Deepgram Token** with a
sealed API key. For WhisperLiveKit, point to an instance with the
Deepgram-compatible `/v1/listen` endpoint that supports linear16 and drains on
`CloseStream`. Select **None** if that instance does not require authentication.

The bridge uses one WebSocket per browser utterance, resamples call audio to
16 kHz mono PCM, and completes the user turn only after a clean stream close.
Settings **Test STT** uses the same protocol with its own short PCM clip.
This protocol is for live calls and Settings tests, not asynchronous voice notes.
