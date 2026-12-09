# mlx-speech: OpenAI-compatible speech on Apple silicon

A small server that gives Ninjy voice calls and voice messages a private speech
engine on a Mac with Apple silicon, running on its GPU through MLX:

| | Model | Endpoint |
|---|---|---|
| STT | `mlx-community/whisper-large-v3-turbo` (mlx-whisper) | `POST /v1/audio/transcriptions` |
| TTS | `mlx-community/Kokoro-82M-bf16` (mlx-audio), English voices | `POST /v1/audio/speech` |

It implements exactly what Ninjy's adapter reads (`src/lib/speech/provider.odin`):
`GET /v1/models` with `voices`; transcriptions as multipart with `json` or `verbose_json`
(Whisper segment confidence); speech streamed sentence by sentence as `pcm` (PCM16, 24 kHz mono)
or `opus` (one Ogg/Opus stream that passes `audio.odin`'s check), plus `wav`.

## Run it as a Ninjy app

`.ninjy/apps/speech-mlx.json`: process `speech` (role `speech`, health `/health`, not
exposed) with the `models` volume as `HF_HOME`, and scripts `pull-models` and `smoke`.

1. Create the app, grant the Mac and run **pull-models** once (≈2 GB; the server itself never downloads).
2. Start the app. It loads and warms both models (≈ 2.5 GB of unified memory).
3. Settings → Voice: add an *OpenAI-compatible transcriptions* and an *OpenAI-compatible speech*
   provider with **Location = Ninjy app → Speech (MLX)**, service `speech`, base path `/v1`, no auth.
4. Another hub on the same Mac (e.g. staging) can use the same process through
   **Location = Bridge and port**: `127.0.0.1:47811` (`MLX_SPEECH_EXTRA_LISTEN`).

## Develop

```sh
cd tools/mlx_speech
uv sync                                   # with the test dependencies
uv run pytest -q                          # contract tests (fake engine, ~1 s)
MLX_SPEECH_REAL=1 uv run pytest -q        # plus a real-model round trip
PORT=47900 HF_HOME=~/.cache/huggingface ./app.sh serve
./app.sh smoke                            # latencies against a running server
```

Measured on a Mac mini (M-series, 24 GB): first TTS audio 80–200 ms, a 7 s clip transcribed
in ≈ 0.46 s, warm start ≈ 4 s.
