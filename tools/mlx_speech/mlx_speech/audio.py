"""Audio plumbing for the speech server: decode uploads, PCM16 and Ogg/Opus output.

Ninjy's adapter (src/lib/speech/provider.odin, audio.odin) reads
- `pcm`: raw little-endian PCM16, 24 kHz mono (duration = bytes / 48000), and
- `opus`: one Ogg/Opus logical stream (OpusHead, OpusTags, audio pages, EOS page),
  validated strictly before it is stored as a voice note.
"""

from __future__ import annotations

import io

import av
import numpy as np

TTS_RATE = 24000
STT_RATE = 16000


class UnsupportedAudio(ValueError):
    """The upload is not audio PyAV can decode."""


def decode_to_mono(data: bytes, rate: int = STT_RATE, max_seconds: float = 600) -> np.ndarray:
    """Decode any container PyAV knows (WAV, Ogg/Opus, WebM, MP3, ...) to float32 mono at `rate`."""
    try:
        container = av.open(io.BytesIO(data), mode="r")
    except av.error.FFmpegError as e:
        raise UnsupportedAudio(f"cannot read audio: {e}") from e
    with container:
        if not container.streams.audio:
            raise UnsupportedAudio("no audio stream")
        resampler = av.AudioResampler(format="flt", layout="mono", rate=rate)
        chunks: list[np.ndarray] = []
        total, limit = 0, int(max_seconds * rate)
        try:
            for frame in container.decode(audio=0):
                for out in resampler.resample(frame):
                    pcm = out.to_ndarray().reshape(-1)
                    chunks.append(pcm)
                    total += len(pcm)
                if total > limit:
                    raise UnsupportedAudio(f"audio is longer than {max_seconds:.0f} s")
            for out in resampler.resample(None):
                chunks.append(out.to_ndarray().reshape(-1))
        except av.error.FFmpegError as e:
            raise UnsupportedAudio(f"cannot decode audio: {e}") from e
    if not chunks:
        return np.zeros(0, dtype=np.float32)
    return np.concatenate(chunks).astype(np.float32, copy=False)


def pcm16(samples: np.ndarray) -> bytes:
    """float32 in [-1, 1] -> little-endian PCM16 bytes."""
    clipped = np.clip(np.asarray(samples, dtype=np.float32), -1.0, 1.0)
    return (clipped * 32767.0).astype("<i2").tobytes()


class _Sink:
    """A write-only file object PyAV muxes into; `drain` hands back what was written."""

    def __init__(self) -> None:
        self._buf = bytearray()

    def write(self, data) -> int:
        self._buf += data
        return len(data)

    def drain(self) -> bytes:
        out = bytes(self._buf)
        self._buf.clear()
        return out


class OggOpusEncoder:
    """Incremental Ogg/Opus encoder for 24 kHz mono float32 chunks.

    `add` returns the Ogg bytes completed so far (pages are cut every ~200 ms, so a
    streaming client hears audio early); `finish` flushes the encoder and writes the
    EOS page. The concatenation of every returned chunk is one valid Ogg/Opus file.
    """

    def __init__(self, bitrate: int = 32000, page_ms: int = 200) -> None:
        self._sink = _Sink()
        self._container = av.open(self._sink, mode="w", format="ogg",
                                  options={"page_duration": str(page_ms * 1000)})
        self._stream = self._container.add_stream("libopus", rate=TTS_RATE)
        self._stream.layout = "mono"
        self._stream.bit_rate = bitrate
        self._pts = 0

    def add(self, samples: np.ndarray) -> bytes:
        data = np.clip(np.asarray(samples, dtype=np.float32), -1.0, 1.0).reshape(1, -1)
        if data.shape[1]:
            frame = av.AudioFrame.from_ndarray(data, format="flt", layout="mono")
            frame.sample_rate = TTS_RATE
            frame.pts = self._pts
            self._pts += data.shape[1]
            for packet in self._stream.encode(frame):
                self._container.mux(packet)
        return self._sink.drain()

    def finish(self) -> bytes:
        for packet in self._stream.encode(None):
            self._container.mux(packet)
        self._container.close()
        return self._sink.drain()
