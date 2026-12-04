# CAM++ VoxCeleb voice asset

This is the unmodified 3D-Speaker CAM++ VoxCeleb ONNX export published by
[sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx/releases/tag/speaker-recongition-models).
The [original ModelScope model](https://www.modelscope.cn/models/iic/speech_campplus_sv_en_voxceleb_16k/resolve/v1.0.2/README.md)
is under [Apache License 2.0](CAMPLUS-LICENSE.txt). Credit goes to the
3D-Speaker authors (ModelScope/Alibaba) and the sherpa-onnx export authors.

- File: 3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx
- SHA-256: 98daf9bcf1c8abf3db374fec4c27a5eda7c58705bb3f180d057b085a72a88bb5
- Model input: utterance-mean-normalised 80-bin log-mel frames from 16 kHz mono audio
- Model output: 512-dimensional speaker embedding

Vite checks the pinned hash before serving the development asset and before
emitting the production asset under the same-origin voice-assets directory.
The browser does not fetch it until a caller requests enrollment, embedding,
or warmup. Inference uses one WASM thread in a dedicated browser worker.

## Browser API

- Call warmSpeakerModel() when a call with speaker lock enabled starts, before
  timing a turn. It fetches the model and creates the worker session.
- Call embedSpeaker(samples, rate) for a 1.2–4 s mono speech window. It accepts
  Int16Array and Float32Array and rejects quiet windows. The returned ms includes
  preprocessing, inference, and the worker round trip.
- Call enrollSpeaker(samples, rate) on a 25–60 s recording. The worker
  averages normalised embeddings from 4 s windows containing enough speech
  and normalises the result. Pair the returned fields with an enrolled_at
  timestamp when saving the voice profile. Discard the recording after use.
- Compare embeddings with speakerCosine. The initial threshold is 0.65.
  A profile with no speaker_lock is treated as disabled.

Run the offline Chromium fixture with
`node tests/voice-speaker-model-browser.mjs` from the repo root with Playwright
and Chromium available. Set PLAYWRIGHT_MODULE or CHROMIUM_EXECUTABLE if using
an existing installation outside the repo. The test uses a production Vite
build, blocks external requests, and measures warmed verification separately
from model initialization. It checks score ordering and PCM16/Float32 parity
without imposing a machine-dependent timing assertion. It also runs both
fixture voices through the real browser capture, VAD, and CallManager for each
codec, substituting a fixture stream for the mic and recording the relay wire.
The report separates PCM hold from worker time and compares post-VAD upload
completion to the lock-off baseline.
