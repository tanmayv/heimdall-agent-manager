# Speaches as a Ninjy app

Run a private OpenAI-compatible speech service on a Heimdall bridge. Whisper
handles transcription (STT) and Kokoro handles synthesis (TTS). The app
binds only to bridge loopback with no public web exposure or API key. Use
a bridge whose local users you trust.

## Choose GPU or CPU

Choose **Speaches (NVIDIA GPU)** for the quickest turn-taking in live calls.
Choose **Speaches (CPU)** if the bridge has no compatible GPU, or install
both and keep CPU as a manually selected fallback.

| Variant | Manifest | STT model | Runtime limits |
| --- | --- | --- | --- |
| NVIDIA GPU | [`speaches.json`](.ninjy/apps/speaches.json) | Large-v3-turbo, float16 | 4 CPUs, 12 GiB system RAM |
| CPU | [`speaches-cpu.json`](.ninjy/apps/speaches-cpu.json) | Multilingual small, int8 | 8 CPUs, 12 GiB system RAM |

GPU uses the CUDA image pinned by digest and NVIDIA CDI device access. It
disables SELinux label separation for that container to allow access to
those devices. CPU uses `latest-cpu` with no GPU device requests. For
reproducible CPU installs, pin a tested digest in [scripts/common.sh](scripts/common.sh).
The system memory limit does not bound GPU VRAM. Models stay resident after
warmup by default. If memory is tight, use CPU or set positive model TTLs
in [speaches.env](speaches.env) to unload idle models.

| Warm test clip | GPU batch STT | CPU batch STT | GPU TTS first audio | CPU TTS first audio |
| --- | ---: | ---: | ---: | ---: |
| English (2.01 s) | 0.55 s | 2.62 s | 0.22 s | 1.28 s |
| Hindi (4.76 s) | 0.71 s | 4.01 s | 0.35 s | 2.94 s |

These are Voice Lab medians from five warm trials per backend and language
with identical synthetic clips per language and the language pinned. STT
measures request start to parsed transcript. TTS measures time to the first
nonempty PCM chunk, before playback. This compared an RTX 3060 with a
Ryzen 5 3600, different Whisper models, precision and container images.
The figures are not whole-call latency or an isolated hardware comparison.

## Register the app

1. On the target Linux bridge, install rootless Podman, Bash, curl and
   Python 3. The bridge service user needs working rootless user namespaces,
   resource limits, several GB of free disk space and outbound access to the
   image registry and Hugging Face for the initial download.
   For NVIDIA only, install a compatible driver and configure NVIDIA
   Container Toolkit CDI so Podman can see `nvidia.com/gpu=all`.
2. Copy this directory's **contents, including `.ninjy`**, to the root of
   a Git repo attached to a Heimdall project. Commit the files to a branch
   available from that repo's `origin`. Make sure there is a checkout on
   the target bridge.
3. In **Settings → Experimental**, enable **Apps & Scripts**. Run the
   following from the app repo root, replacing the project and branch
   placeholders. Run it once per variant you want.

   ```bash
   variant=speaches                # NVIDIA GPU
   # variant=speaches-cpu          # CPU instead
   project='<project-id>'
   branch=main

   ham-ctl app create --project "$project" --manifest ".ninjy/apps/$variant.json" --branch "$branch"
   ```

4. Use the app ID returned by the command to bind its `speech` role,
   grant it access to the checkout on that bridge, and check for a
   published version. Grant only a ref you trust.

   ```bash
   app='<app-id-from-create>'
   bridge='<bridge-id>'
   checkout='/absolute/path/to/app-repo'

   ham-ctl app bind "$app" speech "$bridge" --env prod
   ham-ctl app grant "$app" --bridge "$bridge" --path "$checkout" --env prod
   ham-ctl app check "$app" --env prod
   ```

   The commands below use Production. To use Development instead, use
   `--env dev` consistently, grant that environment's branch, and select
   **Development** under **Environment** in Voice settings.

## Download, start and warm up

1. Download models while the app is stopped.

   ```bash
   ham-ctl app run "$app" pull-models --env prod
   ```

   Use `ham-ctl app show <run-id>` with the returned script run ID and wait
   for a successful exit. If it fails, read `ham-ctl app logs <run-id>`.
   The script pulls the image if missing and seeds the persistent
   `hf-cache` (GPU) or `hf-cache-cpu` (CPU) volume with snapshots from
   the [GPU model aliases](model_aliases.json) or
   [CPU model aliases](model_aliases_cpu.json). The CPU download uses
   standard HTTPS instead of Xet. App environments have separate caches.
2. Start the app and wait for its run to be `running`.

   ```bash
   ham-ctl app start "$app" --env prod
   ```

   Check with `ham-ctl app show <run-id>`. The app uses the prepared image
   and cache with `HF_HUB_OFFLINE=1`. Its `/health` probe alone does not
   confirm that the models are cached.
3. With the app still running, warm up both models.

   ```bash
   ham-ctl app run "$app" warmup --env prod
   ```

   Use `ham-ctl app show <run-id>` and `ham-ctl app logs <run-id>` on
   the warmup script run. CPU warms Whisper with the model-load endpoint
   and Kokoro with a short synthesis request, since the CPU image's
   model-load endpoint only handles Whisper. Keep `PRELOAD_MODELS` unset
   in [speaches.env](speaches.env). It queries Hugging Face at startup and
   can fail in offline mode.

If you already run Speaches outside Ninjy, the recipe uses its own assigned
port, container and cache. You can configure the existing server with
**Bridge and port** instead. If two GPU instances cannot fit in VRAM,
use the existing instance, choose the CPU app or arrange downtime before
warming a replacement.

## Configure Settings → Voice

For each installed variant, create two providers with **Add provider**.

| Setting | STT | TTS |
| --- | --- | --- |
| **Kind** | **Speech to text (STT)** | **Text to speech (TTS)** |
| **Protocol** | **OpenAI-compatible transcriptions** | **OpenAI-compatible speech** |
| **Model**, GPU | `deepdml/faster-whisper-large-v3-turbo-ct2` | `speaches-ai/Kokoro-82M-v1.0-ONNX` |
| **Model**, CPU | `Systran/faster-whisper-small` | `speaches-ai/Kokoro-82M-v1.0-ONNX` |
| **Voice** | — | `af_heart` (English) or `hf_alpha` (Hindi) |

For both, set **Location** to **Ninjy app**, choose the installed **App**
(**Speaches (NVIDIA GPU)** or **Speaches (CPU)**), select **Production**
under **Environment**, and choose `speaches` under **HTTP service**. Keep
**Base path** at `/v1` and **Authentication** at **None**. Use
**Refresh choices** and the full model IDs above. Keep TTS at 24,000 Hz,
PCM and speed 1. Click **Save provider** for each provider.

Under **Test providers**, use **Check connection**, **Test STT**,
**Test TTS** and **Round trip** before selecting the pair in **Voice
profile**. If you installed both variants, you can switch between the
saved pairs in the profile without editing either pair. See the
[full Voice settings guide](../../README.md#add-the-stt-and-tts-providers)
for field-by-field steps, profile settings and troubleshooting.
