"""MLX engines: Whisper (mlx-whisper) for STT, Kokoro (mlx-audio) for TTS.

MLX work runs on ONE dedicated thread (`Engines.run`): the models are not
thread-safe and share one GPU, so requests queue instead of competing.
"""

from __future__ import annotations

import asyncio
import os
import re
import shutil
import tempfile
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path
from typing import Iterator

import numpy as np

DEFAULT_STT_MODEL = "mlx-community/whisper-large-v3-turbo"
DEFAULT_TTS_MODEL = "mlx-community/Kokoro-82M-bf16"
DEFAULT_VOICE = "af_heart"
# Kokoro voice prefixes: first letter is the language (a = American, b = British English).
ENGLISH_VOICE_PREFIXES = ("a", "b")


@dataclass
class Transcript:
    text: str
    language: str
    duration: float
    segments: list[dict] = field(default_factory=list)


def split_sentences(text: str) -> list[str]:
    """Split for streaming: each sentence is synthesized and sent as soon as it is ready."""
    pieces = [p.strip() for p in re.split(r"(?<=[.!?…;:])\s+|\n+", text)]
    out: list[str] = []
    for p in pieces:
        if not p:
            continue
        # A lone fragment ("Hi.", "1.") sounds clipped on its own; keep it with its neighbour.
        if out and len(out[-1]) < 4:
            out[-1] = f"{out[-1]} {p}"
        else:
            out.append(p)
    return out


# espeak-ng copies its data directory into a 160-byte buffer (N_PATH_HOME) and exits the
# whole process when the truncated path has no phontab. A Ninjy app's checkout lives at
# .../apps/<app>/code/<commit>/, which pushes the bundled espeakng_loader data past that.
# phonemizer resolve()s the path it is given, so a symlink does not help: use a copy.
ESPEAK_PATH_LIMIT = 150


def short_espeak_data_path(data_path: str, cache_dir: str | None = None) -> str:
    """`data_path` when espeak can hold it, else a copy of it under a short directory."""
    if len(os.path.realpath(data_path)) <= ESPEAK_PATH_LIMIT:
        return data_path
    src = Path(data_path)
    stamp = f"{src.resolve()}:{(src / 'phontab').stat().st_size}:{(src / 'phondata').stat().st_mtime_ns}"
    base = Path(cache_dir or tempfile.gettempdir()).resolve()
    if len(str(base)) > ESPEAK_PATH_LIMIT - 40:
        base = Path("/tmp").resolve()
    copy = base / f"mlx-speech-espeak-{os.getuid()}"
    marker = copy / ".source"
    if not (marker.is_file() and marker.read_text() == stamp):
        staging = base / f"{copy.name}.{os.getpid()}"
        shutil.rmtree(staging, ignore_errors=True)
        shutil.copytree(src, staging)
        (staging / ".source").write_text(stamp)
        old = base / f"{copy.name}.old.{os.getpid()}"
        if copy.exists():
            copy.rename(old)
        staging.rename(copy)  # a concurrent reader sees the old copy or the new one, never half of one
        shutil.rmtree(old, ignore_errors=True)
    return str(copy)


def use_short_espeak_data_path() -> None:
    """Point the espeak fallback of Kokoro's English G2P at a path espeak can hold."""
    import espeakng_loader
    import misaki.espeak  # noqa: F401  (sets the bundled data path on import; overridden below)
    from phonemizer.backend.espeak.wrapper import EspeakWrapper

    EspeakWrapper.set_data_path(short_espeak_data_path(espeakng_loader.get_data_path()))


class Engines:
    """The real MLX models. Tests substitute an object with the same methods."""

    def __init__(self, stt_model: str = DEFAULT_STT_MODEL, tts_model: str = DEFAULT_TTS_MODEL,
                 default_voice: str = DEFAULT_VOICE) -> None:
        self.stt_model = stt_model
        self.tts_model = tts_model
        self.default_voice = default_voice
        self._pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="mlx")
        self._kokoro = None
        self._voices: list[str] = []

    # -- lifecycle -------------------------------------------------------------
    async def run(self, fn, *args):
        return await asyncio.get_running_loop().run_in_executor(self._pool, fn, *args)

    def load(self) -> None:
        """Load both models (from the Hugging Face cache; HF_HUB_OFFLINE=1 at runtime)."""
        from huggingface_hub import snapshot_download
        from mlx_audio.tts.utils import load_model

        use_short_espeak_data_path()
        self._kokoro = load_model(self.tts_model)
        # mlx-audio caches only the files Kokoro needs, so ask the model where it was loaded
        # from: an offline snapshot_download of the repo would call the cache incomplete.
        voices_dir = Path(self._kokoro.config.model_path) / "voices"
        self._voices = sorted(p.stem for p in voices_dir.glob("*.safetensors")
                              if p.stem[:1] in ENGLISH_VOICE_PREFIXES)
        if self.default_voice not in self._voices:
            raise RuntimeError(f"default voice {self.default_voice!r} is not an English voice of {self.tts_model}")
        snapshot_download(self.stt_model)  # fail now, not on the first request, if it is missing

    def warmup(self) -> None:
        """One short synthesis and transcription: compiles kernels and loads the G2P pipeline."""
        audio = np.concatenate(list(self.synthesize("Warming up the speech models.", self.default_voice, 1.0)))
        idx = np.arange(0, len(audio), 1.5)
        self.transcribe(np.interp(idx, np.arange(len(audio)), audio).astype(np.float32), "en", False)

    def close(self) -> None:
        self._pool.shutdown(wait=True, cancel_futures=True)

    # -- models ----------------------------------------------------------------
    @property
    def voices(self) -> list[str]:
        return self._voices

    def transcribe(self, audio16k: np.ndarray, language: str | None, verbose: bool) -> Transcript:
        import mlx_whisper

        duration = len(audio16k) / 16000
        if duration < 0.1:
            return Transcript(text="", language=language or "", duration=duration)
        result = mlx_whisper.transcribe(audio16k, path_or_hf_repo=self.stt_model,
                                        language=language or None, verbose=None)
        segments = []
        if verbose:
            keys = ("id", "seek", "start", "end", "text", "tokens", "temperature",
                    "avg_logprob", "compression_ratio", "no_speech_prob")
            segments = [{k: s.get(k) for k in keys} for s in result.get("segments", [])]
        return Transcript(text=result.get("text", "").strip(), language=result.get("language") or language or "",
                          duration=duration, segments=segments)

    def synthesize(self, text: str, voice: str, speed: float) -> Iterator[np.ndarray]:
        """24 kHz float32 audio for `text`, one array per Kokoro segment."""
        assert self._kokoro is not None, "models are not loaded"
        for result in self._kokoro.generate(text, voice=voice, speed=speed, lang_code=voice[0]):
            yield np.asarray(result.audio, dtype=np.float32).reshape(-1)


def from_env() -> Engines:
    return Engines(stt_model=os.environ.get("MLX_SPEECH_STT_MODEL", DEFAULT_STT_MODEL),
                   tts_model=os.environ.get("MLX_SPEECH_TTS_MODEL", DEFAULT_TTS_MODEL),
                   default_voice=os.environ.get("MLX_SPEECH_VOICE", DEFAULT_VOICE))
