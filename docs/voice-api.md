# Voice configuration API

All routes below are under `/api/v1/voice` and require a user session. Providers and the single profile are scoped to that user. An unknown or foreign identifier returns the same 404. Standard Hub response envelopes put successful values in `data`.

| Method and path | Operation |
| --- | --- |
| `GET /providers` | List configured providers in `providers`. |
| `POST /providers` | Create a provider with a Hub-assigned ID. |
| `GET /providers/{id}` | Read a provider and credential binding metadata, never credentials. |
| `PUT /providers/{id}` | Replace provider configuration. Omitted fields take defaults. Kind is immutable. |
| `DELETE /providers/{id}` | Delete a provider. First remove it from your profile if referenced. |
| `GET /providers/{id}/target` | Resolve the current execution bridge and address. |
| `PUT /providers/{id}/secrets` | Replace the execution bridge's credential bundle using an opaque vault token. |
| `GET /profile` | Read the saved profile, or 404 if unset. |
| `PUT /profile` | Create or replace the profile. |
| `DELETE /profile` | Remove the profile. |

Provider responses contain `id`, `owner_user_id`, `config`, credential binding metadata, `connection_revision`, and timestamps. The `config` object can be sent back as the body of a provider write. A provider write accepts `name`, `kind` (`stt` or `tts`), `protocol` and `location`. Protocols are `openai-transcriptions`, `openai-realtime-transcription` (STT), and `openai-speech` and `elevenlabs-stream-input` (TTS). Runtime support and connection tests are separate from this registry.

For ElevenLabs, use an HTTPS engine URL, `base_path: "/v1"`, `auth_style: "header"`, and `auth_name: "xi-api-key"`. Put the key in the sealed API-key field. The adapter connects to `/text-to-speech/{voice}/stream-input`, requests PCM24 for live calls and Ogg Opus for collected notes, and uses `/models` for health checks.

| Location kind | Fields |
| --- | --- |
| `app` | `app_id`, `env` (`prod` or `dev`), and named HTTP `service`. No address is saved. |
| `bridge` | Owned `bridge_id`, `port`, optional `host` (default `127.0.0.1`) and `scheme` (default `http`). |
| `url` | `url` and owned `run_from_bridge_id`. HTTPS is required unless `allow_plain_http` is true. Userinfo, queries and fragments are not allowed in the base URL. |

Optional provider fields are `base_path` (default `/v1`), `auth_style` (`bearer`, `header`, `query`, or `none`), `auth_name` (for header/query), `headers` (name, value, secret), `tls_verify` (default true), `ca_pem`, `connect_timeout_ms` (5,000), `request_timeout_ms` (30,000), `model`, `voice`, `language`, `speed` (1), `sample_rate` (24,000), `response_format` (`pcm`), and `extra_json` (a JSON object encoded as text). Do not put credentials in any configuration field. A secret header's value must be empty or absent. Hop-by-hop headers, Host, and Content-Length cannot be configured.

A profile accepts `enabled`, `stt_provider_id`, `tts_provider_id`, `language` (default `auto`), `voice_by_language` (map from language code to voice), `vad` (`threshold`, `min_speech_ms`, `silence_ms`, `barge_in_ms`), `interrupt_policy` (`cancel` or `queue`), `tool_cue`, and `auto_hangup_min` (default 30, 0 disables). The selected providers must belong to the requester and match their STT/TTS role.

`vad.barge_in_ms` (1–10,000, default 1,500) controls how much detected speech over the reply stops playback without waiting for transcription. Brief untranscribed sounds only duck playback. A non-echo transcript can still interrupt immediately.

## Resolve on connection

For an app, Apps & Scripts authorizes access and reads only a ready service in the environment's current run. A stopped app or service without a ready endpoint returns 409 with “app not running”. A deleted app returns 404. The target contains `bridge_id`, `address`, `port`, `run_id`, `generation`, `connection_revision`, and `reseal_required`. For an app, the adapter must run on the resolved `bridge_id`. The returned loopback address and port are informational. That bridge verifies the app run and service generation and dials the local session port it finds. Never forward the app target to another bridge or cache the port. Re-resolve before every connection and when the app run or service generation changes.

## Save credentials

The browser resolves the target, reads the bridge's current `unseal_boot_id`, and seals this document under the account vault's current epoch.

```json
{
  "provider_id": "vp_example",
  "bridge_id": "brg_example",
  "boot_id": "current boot ID",
  "version": "fresh random ID",
  "ts": 1796225100000,
  "nonce": "another fresh random ID",
  "body": {"api_key": "example", "secret_headers": [{"name":"X-Speech-Token","value":"example"}]}
}
```

Send only `{bridge_id, version, sealed, connection_revision}` to the secrets route. Use the revision from the provider record being edited and confirm it matches the resolved target. The Hub checks that revision before relaying and again before accepting the bridge acknowledgement. The Hub forwards the seal unread and persists only the bridge ID and version after acknowledgement. The bridge checks epoch, provider, route version, its own bridge and boot IDs, timestamp and replay. Each update stages ciphertext in an immutable `<data_dir>/bridge/voice-secrets/<provider_id>/<version>` file with mode `0600` on POSIX. Readers load only the version selected by the Hub, using a held epoch key. For a rotation on the same connection, a lost reply or failed Hub commit leaves the preceding version usable. Retry with a fresh version and nonce after checking the current binding. Send an empty API key and empty header list to select a version with no credentials. Earlier sealed files are retained on the bridge.

As with provider profiles, bridge binding is enforced by the receiving bridge. It does not cryptographically isolate the payload from another device that holds the same account epoch key. If the execution bridge changes, the target reports `reseal_required` and the user must re-enter credentials on the new target. Saving changed connection coordinates, protocol, authentication routing or TLS settings atomically changes the revision and removes the old bridge binding. The provider stays unavailable for tests until the replacement is acknowledged, even if the execution bridge is unchanged. The old version remains reserved rather than reactivated. A display name or model edit does not change this binding. Previous bridge files are not migrated. Deleting the Hub record prevents further use through the registry but does not delete files on the bridge.

## Test a configured provider

In **Settings → Voice**, save the provider before loading model choices or running tests. Enter model and voice IDs manually if the engine does not advertise them. A round trip uses the selected STT and TTS providers in sequence. The input is either a browser recording or a bundled synthetic speech sample, and the output plays as a preview.

`POST /api/v1/voice/providers/{id}/test` accepts exactly one operation.

| Operation | Request fields | Successful result |
|---|---|---|
| `health` | `op` | HTTP status and elapsed milliseconds in `metrics`, plus `models` with `id` and optional `voices` (IDs) advertised by `GET {base}/models`. Raw upstream JSON is never forwarded. |
| `stt` | `op`, `audio_b64` | `text`, optional detected `language`, and `metrics.stt_seconds` |
| `tts` | `op`, `text` | `audio_b64`, `audio_format: "pcm"`, `sample_rate: 24000`, and duration/character metrics |

Use PCM WAV or Ogg/Opus, encoded with standard base64, for an STT test of up to 10
seconds and 4 MiB decoded. A TTS test takes up to 300 Unicode characters and
returns at most 10 seconds of mono little-endian PCM16. A provider failure
returns `ok: false` and an `error` code, without echoing upstream diagnostic
text. Invalid requests, authorization failures and unavailable bridge
connections use the normal HTTP error envelope.

The Hub resolves the current execution bridge for each test. For an app
location it sends only the run ID, service name and generation as target
coordinates. The bridge checks its running local session immediately before
the request. When the bridge reports a stale or missing service before dialing,
the Hub re-resolves and retries at most once if the endpoint tuple changed.
The Hub records the last test status and metrics if the provider settings and
secret version still match. Test audio and transcripts are not saved there.

## Live calls

Live calls require an enabled profile with an STT and a TTS provider, an ACP
agent instance, and an authenticated user. They are process-local on the Hub.
An in-progress call does not survive a Hub restart. No raw audio, interim
transcript, or TTS text is persisted by the relay.

`POST /api/v1/voice/sessions` acquires audio focus. Send
`{"agent_instance_id":"inst_…","device_id":"browser-tab-id"}`. The device ID
should remain stable across reloads of the same tab. The response identifies
`session_id`, `epoch`, `device_id`, `agent_instance_id`, `state`, and
`counters`. If another device or conversation holds focus, HTTP 409 returns the
current focus in the same data shape. To move the same call, repeat the POST
with `action: "move"` and the displayed `expected_session_id` and
`expected_epoch`. The requested `agent_instance_id` receives the call. Moving
to another agent or device preserves the session ID, advances the epoch and
retires the previous attachment. Use `action: "replace"` with the same
comparison fields to end the old call and get a new session. A stale
comparison never moves focus.

Explicit Hang up posts to `/api/v1/voice/sessions/release` with the selected
claim's `session_id`, `device_id` and `epoch`. It does not require an open
WebSocket. The Hub returns 204 for a successful release or a claim that is
already gone or no longer matches. A moved call cannot be ended by its old
device. The browser waits for this release before sending a new selection,
even if the first selection is still in flight. Closing a connection without
an explicit Hang up still pauses the call for the usual grace period.

Connect to `GET /api/v1/voice/sessions/{session_id}?device_id=…&epoch=…&ticket=…`
with the normal short-lived user WebSocket ticket. Obtain a fresh ticket for
each connection. A second WebSocket cannot attach concurrently with a live one.
After a user-initiated move, the previous socket receives `voice_device_revoked` before the
new socket can relay audio. If its transport is still closing, retry the new
attachment with a fresh ticket. Reconnect with the same session ID and epoch
within two minutes after device loss. Route changes are not detach events.

An agent token can call `POST /api/v1/agent-actions/voice/transfer` with the
agent-action envelope and params `{target, summary, back}`. The caller must hold
the account's current call. The target is a same-owner, running and ready live
voice instance, specified by ID or an unambiguous name. Set `back: true` with no
target to select the previous holder. The summary is a sealed chat body, limited
to 1,024 bytes before sealing. The Hub admits the move before saving the
summary through ordinary agent chat, then notifies the recipient after focus
moves. This operation does not launch instances.

The previous browser socket receives `voice_call_moved` with a `focus` object
containing the new instance, conversation, name and epoch. The old attachment
must retire before the browser can reattach. If it missed that control frame,
the browser can post its claim to `/api/v1/voice/sessions/focus` to follow the
latest agent handoff on the same device, or receive 204 if the claim is no
longer valid. Hang up still works from that claim. Browser speech posts carry
the current claim in the ephemeral `call_focus` field of the regular chat
request. Missing or stale claims are rejected for live-call transcripts. Regular
typed messages do not need a focus claim.

The Hub emits `voice_status` with `phase` (`waking`, `ready`, or `failed`),
`agent`, `machine`, `provider`, `model`, and `error`. These are not chat
messages. The TTS attachment opens before the confirmed agent start so the
browser can send the waking template and hear it while startup is in flight.
Only TTS and lifecycle controls are admitted before ready. If opening TTS
fails, the Hub sends `voice_tts_unavailable` and the browser may use local
speech synthesis for status only. For a failed launch, the browser plays the
failed status, then releases the claim. The Hub also ends an unresponsive failed
attachment after a bounded grace period. The Hub sends a `ping` every 20 seconds. Respond with
`{"type":"pong"}`. Three missed heartbeats pause the call. An attached socket
also accepts `{"type":"hangup"}`. The final state includes request/message counters.
The call has a two-hour hard cap and uses the profile's silence hangup limit.

The bridge emits `voice_codec` with `codec: "pcm16"` (raw mono 24 kHz
little-endian) or `"ogg-opus"` (a container per utterance for remote file STT).
Realtime STT always uses PCM. Add `ogg_opus=1` to the attachment URL only
if the browser can encode Opus. Missing capability selects PCM16 even for
remote file STT. Open capture with
`{"type":"speech.start","utterance_id":"u1"}`, send audio, then
`speech.end` with the same ID (or `speech.discard`). Each binary packet is
one stream byte (1 uplink, 2 downlink), four big-endian sequence bytes starting
at zero per socket and per direction, then at most 4096 bytes of audio. Capture
must stop before 60 seconds. Realtime STT opens on first speech and closes after
20 seconds without speech. After `speech.end` or `speech.discard` wait for
`speech.ready` with the same `utterance_id` before sending another capture.
The final transcript, if any, precedes `speech.ready`. An early
`speech.start` gets `speech.busy` for its ID. Stop that capture, discard it,
and retry after readiness. The Hub does not forward its buffered uplink.

PCM16 calls using REST transcription can receive `transcript.partial` with
`stage: "snapshot"` while capture is active. Snapshots contain the growing
utterance, not a text delta. An empty replacement clears the previous
hypothesis. A skipped, failed, or cancelled request emits no replacement.
Snapshots run at roughly 0.9 seconds of new audio per
request, with a 2.7-second first window in Auto before a language is detected.
The bridge skips snapshots when the speech queue is busy and cancels any
pending preview when capture ends or is discarded. Remote Ogg/Opus is sent as a
complete file at the end and does not produce these snapshots. Snapshot text is
only for the on-device caption, and does not trigger barge-in or post a message.
Native realtime partials have no snapshot stage and carry incremental text
deltas. The browser accumulates them per utterance before filtering.

Only final, nonempty transcripts should be sealed and posted to the existing
chat send route with `metadata.voice.source = "call"` and `utterance_id`.
Typed call turns use `source = "typed"`. Replies stay on the normal sealed
chat/assistant-stream path. Observe and decrypt the existing assistant output
on the call device, and send `tts.text` with a `turn_id`, `turn_seq`,
`text` (delta), and `final`. Assign a positive, increasing `turn_seq` to
each new turn, starting at 1 on each attachment. Reuse that number for
all text chunks and cancellation of that turn. Never send reasoning, tools, or output from another conversation.
The bridge filters speakable text, then emits `tts.segment`, PCM packets, and
`tts.segment.end` with the speakable text for that segment, then
`tts.turn.end` after all segments of a finalized turn have drained. A device
can mark an unambiguously matched source-text boundary as heard only after
playback reaches that segment end. `tts.cancel` with the same `turn_id` and `turn_seq` stops active and
prefetched speech. Late chunks from an older or cancelled turn are ignored. Discard local playback immediately. If the assistant turn is still live,
use the existing agent turn cancellation route with the observed
`expected_launch_epoch` and the root `expected_turn_id` from the
`assistant_segment` stream (omit any segment suffix). The bridge compares
both in the ACP dispatcher before sending native cancellation. A stale
handle does not cancel a newer turn. A completed reply may still have
queued audio, so barge-in only cancels its playback and TTS.

With `interrupt_policy: "queue"`, the browser does not duck, clear, or cancel
the current answer when it detects speech. It sends confirmed spoken
transcripts in order after the preceding turn and its playback finish.
Backgrounding closes the voice attachment, stops capture/playback, and drops
unsent speech. Foregrounding resumes the same call within the two-minute
device-loss grace. See the [mobile checklist](voice/mobile-call-checklist.md).

The Hub routes `voice_open`, `voice_data`, and `voice_close` on existing
authenticated bridge connections. Audio frames on that hop use base64. The
relay binds each attachment to its bridge connection generation and bounds
both queues. Slow or disconnected consumers cannot accumulate unlimited audio.

On separate STT and TTS bridges, only the STT bridge can emit transcripts
or codec/readiness. Only the TTS bridge can emit speech audio and segment
controls. Lifecycle events originate on the Hub. A speech bridge refusing
an attachment (for example, at capacity) ends that attachment and the
Hub closes the other bridge stream rather than leaving a silent live socket.
