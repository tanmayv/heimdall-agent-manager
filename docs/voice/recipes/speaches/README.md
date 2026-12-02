# Speaches as a Ninjy app

This recipe runs a local OpenAI-compatible speech service on a Heimdall bridge.
Whisper handles transcription and Kokoro handles speech synthesis. The service
binds only to bridge loopback and has no app web exposure or API key by default.
Use a bridge whose local users you trust.

## Install

1. On the chosen Linux bridge, install rootless Podman, Bash, curl and Python 3.
   Ensure the bridge service user can run Podman with rootless user namespaces
   and resource limits. For NVIDIA, install a compatible driver and configure
   NVIDIA Container Toolkit CDI so Podman can see `nvidia.com/gpu=all`.
2. Copy this directory's **contents, including `.ninjy`**, to the root of a Git
   repo attached to a Heimdall project. Commit the files on a branch available
   from that repo's `origin`. Make sure the bridge has a checkout of the project.
3. Enable the **Apps & Scripts** experiment. From the app repo root, register
   one variant. Use `speaches` for NVIDIA GPU or `speaches-cpu` for CPU.
   Replace the example project ID, bridge ID, checkout path and branch.

   ```bash
   app=speaches                   # or speaches-cpu
   project='<project-id>'
   bridge='<bridge-id>'
   checkout='/absolute/path/to/app-repo'
   branch=main

   ham-ctl app create --project "$project" --manifest ".ninjy/apps/$app.json" --branch "$branch"
   ham-ctl app bind "$app" speech "$bridge" --env prod
   ham-ctl app grant "$app" --bridge "$bridge" --path "$checkout" --env prod
   ham-ctl app check "$app" --env prod
   ```

   The owner grants the committed app and its scripts permission to run on
   that bridge. Grant only a ref you trust. If name lookup is ambiguous, use
   the app ID returned by `app create`. For dev, use the matching environment
   consistently and grant its branch separately.

## Download, start and warm up

1. Download the models while the app is stopped.

   ```bash
   ham-ctl app run "$app" pull-models --env prod
   ```

   Use `ham-ctl app show <run-id>` on the returned script run ID and
   wait for the download to finish successfully. If it fails, check
   `ham-ctl app logs <run-id>` before going on.

2. Start the app.

   ```bash
   ham-ctl app start "$app" --env prod
   ```

   Check the app run with `ham-ctl app show <run-id>`. Wait until its
   status is `running` and leave it running for warmup.

3. Warm up the running app.

   ```bash
   ham-ctl app run "$app" warmup --env prod
   ```

   Use `ham-ctl app show <run-id>` on the warmup script's run ID to check
   that it finished successfully and `ham-ctl app logs <run-id>` for the
   result of loading each model.

- **`pull-models`** pulls the image if missing and downloads the model
  snapshots named in [model_aliases.json](model_aliases.json) from Hugging
  Face. Allow outbound registry and Hugging Face access and several GB of
  disk space on the bridge for this step. It seeds the app's private
  `hf-cache` volume, which persists across runs and is separate for each
  app and environment. Stop the app before running this script again.
- **Start** uses the prepared image and the cached models. Runtime uses
  `HF_HUB_OFFLINE=1` and does not pull an image or download models. The app
  health probe checks `/health`, which does not prove the models are cached.
- **`warmup`** loads both models via the running `speaches` process's
  private endpoint. Run it after a start if you want to avoid cold model
  loading on the first request. Do not set `PRELOAD_MODELS` in
  [speaches.env](speaches.env). It queries Hugging Face at startup and can
  fail in offline mode.

## NVIDIA, CPU and the existing Riverwood service

The NVIDIA variant uses the CUDA image pinned by digest, CDI device access
and float16 Whisper inference. It disables SELinux label separation for that
container so it can access the NVIDIA CDI devices. Use the CPU app if you do
not need GPU access or cannot allow that setting. The CPU variant uses
`latest-cpu`, no GPU devices and int8 Whisper inference. Pin a tested CPU
digest in `scripts/common.sh` if you need reproducible installs. CPU inference
may take longer, especially with the bundled large Whisper model.

Both variants limit the container to 12 GiB of system memory and four CPUs.
This does **not** bound GPU VRAM. The models stay resident after warmup by
default. If GPU memory is tight, use CPU or set positive model TTLs in
`speaches.env` to let idle models unload.

The Riverwood quadlet in `~/services/speech` can keep its `speaches` container
and `127.0.0.1:8770` unchanged. Ninjy assigns its own loopback port and the
container is named `ninjy-speaches-<port>`. It uses neither the quadlet's files
nor its cache. If both cannot fit in VRAM and you want to switch to the GPU
app, arrange downtime for the existing users and stop the quadlet yourself
before warming up the app. Keep it running if you only want to register it
as a provider.

## Add the provider in Settings → Voice

Use this when Voice settings are available. Add the same location twice,
once for transcription (STT) and once for synthesis (TTS).

| Use | Protocol | Model |
| --- | --- | --- |
| Speech to text | OpenAI transcriptions | `whisper-1` → `deepdml/faster-whisper-large-v3-turbo-ct2` |
| Text to speech | OpenAI speech | `tts-1` → `speaches-ai/Kokoro-82M-v1.0-ONNX` |

- **Ninjy app** for this recipe. Pick the registered app, environment and
  `speaches` service. Start the app first. You do not need to copy its port.
- **Bridge + port** for the existing quadlet. Pick Riverwood, scheme
  `http`, host `127.0.0.1`, and port `8770`. This uses the existing service
  without installing the app.

For both, set base path `/v1` and choose **None** for auth if the service has
no API key. Enter the model aliases manually if discovery shows only full
model IDs. Choose a Kokoro voice such as `af_heart` for English or `hf_alpha`
for Hindi. Use **Check connection**, **Test STT** and **Test TTS**, then select
the providers in your voice profile. Leave the language on **Auto** unless
you want to pin one.
