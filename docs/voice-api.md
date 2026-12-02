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

| Location kind | Fields |
| --- | --- |
| `app` | `app_id`, `env` (`prod` or `dev`), and named HTTP `service`. No address is saved. |
| `bridge` | Owned `bridge_id`, `port`, optional `host` (default `127.0.0.1`) and `scheme` (default `http`). |
| `url` | `url` and owned `run_from_bridge_id`. HTTPS is required unless `allow_plain_http` is true. Userinfo, queries and fragments are not allowed in the base URL. |

Optional provider fields are `base_path` (default `/v1`), `auth_style` (`bearer`, `header`, `query`, or `none`), `auth_name` (for header/query), `headers` (name, value, secret), `tls_verify` (default true), `ca_pem`, `connect_timeout_ms` (5,000), `request_timeout_ms` (30,000), `model`, `voice`, `language`, `speed` (1), `sample_rate` (24,000), `response_format` (`pcm`), and `extra_json` (a JSON object encoded as text). Do not put credentials in any configuration field. A secret header's value must be empty or absent. Hop-by-hop headers, Host, and Content-Length cannot be configured.

A profile accepts `enabled`, `stt_provider_id`, `tts_provider_id`, `language` (default `auto`), `voice_by_language` (map from language code to voice), `vad` (`threshold`, `min_speech_ms`, `silence_ms`), `interrupt_policy` (`cancel` or `queue`), `tool_cue`, and `auto_hangup_min` (default 30, 0 disables). The selected providers must belong to the requester and match their STT/TTS role.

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
