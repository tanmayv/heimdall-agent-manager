"""Contract tests: the server answers exactly what Ninjy's speech adapter reads
(src/lib/speech/provider.odin, audio.odin). A fake engine keeps them fast; set
MLX_SPEECH_REAL=1 to run the real-model test too."""

import asyncio
import io
import json
import os
import wave
from pathlib import Path

import numpy as np
import pytest
from fastapi.testclient import TestClient

from mlx_speech import audio
from mlx_speech.app import create_app
from mlx_speech.engines import ESPEAK_PATH_LIMIT, Engines, Transcript, short_espeak_data_path, split_sentences
from oggcheck import ogg_duration

STT, TTS = "mlx-community/whisper-large-v3-turbo", "mlx-community/Kokoro-82M-bf16"


class FakeEngines:
    stt_model, tts_model, default_voice = STT, TTS, "af_heart"
    voices = ["af_heart", "am_adam", "bf_emma"]

    def __init__(self):
        self.calls = []

    async def run(self, fn, *args):
        return fn(*args)

    def transcribe(self, pcm, language, verbose):
        self.calls.append(("stt", len(pcm), language, verbose))
        segs = [{"id": 0, "start": 0.0, "end": 1.0, "text": " hello", "avg_logprob": -0.2, "no_speech_prob": 0.01}]
        return Transcript(text="hello there", language=language or "en", duration=len(pcm) / 16000,
                          segments=segs if verbose else [])

    def synthesize(self, text, voice, speed):
        self.calls.append(("tts", text, voice, speed))
        n = int(24000 * 0.25 * len(text.split()))  # 0.25 s per word
        t = np.arange(n) / 24000
        yield (0.3 * np.sin(2 * np.pi * 220 * t)).astype(np.float32)


@pytest.fixture
def fake():
    return FakeEngines()


@pytest.fixture
def client(fake):
    with TestClient(create_app(fake, load=False)) as c:
        yield c


def wav_bytes(seconds=1.0, rate=16000):
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1), w.setsampwidth(2), w.setframerate(rate)
        w.writeframes((np.sin(np.arange(int(seconds * rate)) / 5) * 8000).astype("<i2").tobytes())
    return buf.getvalue()


def test_models_listing_has_ids_tasks_and_voices(client):
    data = client.get("/v1/models").json()["data"]
    by_task = {m["task"]: m for m in data}
    assert by_task["automatic-speech-recognition"]["id"] == STT
    assert by_task["text-to-speech"]["id"] == TTS
    assert by_task["text-to-speech"]["voices"] == FakeEngines.voices
    assert client.get("/v1/audio/voices").json()["voices"][0] == {"id": "af_heart", "name": "af_heart"}
    assert client.get("/health").json()["status"] == "ok"


@pytest.mark.parametrize("fmt", ["json", "verbose_json"])
def test_transcription_json_shapes(client, fake, fmt):
    r = client.post("/v1/audio/transcriptions", files={"file": ("clip.wav", wav_bytes(), "audio/wav")},
                    data={"model": STT, "language": "en-US", "response_format": fmt})
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["text"] == "hello there" and body["language"] == "en"
    assert fake.calls[-1][2] == "en", "BCP 47 tags reach Whisper as the primary subtag"
    assert abs(fake.calls[-1][1] - 16000) < 200, "audio is resampled to 16 kHz mono"
    if fmt == "verbose_json":
        seg = body["segments"][0]
        assert {"no_speech_prob", "avg_logprob"} <= seg.keys() and body["duration"] > 0
    else:
        assert "segments" not in body


def test_transcription_accepts_ogg_opus_upload(client, fake):
    enc = audio.OggOpusEncoder()
    ogg = enc.add(np.zeros(24000, dtype=np.float32)) + enc.finish()
    r = client.post("/v1/audio/transcriptions", files={"file": ("clip.ogg", ogg, "audio/ogg")},
                    data={"model": STT, "response_format": "json"})
    assert r.status_code == 200, r.text
    assert fake.calls[-1][2] is None, "no language means auto-detect"


def test_transcription_rejects_bad_input(client):
    files = {"file": ("clip.wav", b"not audio", "audio/wav")}
    assert client.post("/v1/audio/transcriptions", files=files, data={"model": STT}).status_code == 400
    r = client.post("/v1/audio/transcriptions", files={"file": ("c.wav", wav_bytes(), "audio/wav")},
                    data={"model": "other-model"})
    assert r.status_code == 400 and r.json()["error"]["param"] == "model"


def test_speech_pcm_is_pcm16_24k_and_streams_per_sentence(client, fake):
    text = "Hello there. How are you today? Fine."
    r = client.post("/v1/audio/speech", json={"model": TTS, "input": text, "voice": "am_adam",
                                              "response_format": "pcm", "speed": 1.0})
    assert r.status_code == 200 and r.headers["content-type"] == "audio/pcm"
    words = len(text.split())
    assert len(r.content) == words * 0.25 * 24000 * 2, "bytes / 48000 is the duration Ninjy computes"
    tts_calls = [c for c in fake.calls if c[0] == "tts"]
    assert [c[1] for c in tts_calls] == ["Hello there.", "How are you today?", "Fine."]
    assert all(c[2] == "am_adam" for c in tts_calls)


def test_speech_opus_passes_ninjys_ogg_check(client):
    text = "One two three four. Five six seven eight."
    r = client.post("/v1/audio/speech", json={"model": TTS, "input": text, "voice": "af_heart",
                                              "response_format": "opus", "speed": 1.0})
    assert r.status_code == 200 and r.headers["content-type"] == "audio/ogg"
    assert ogg_duration(r.content) == pytest.approx(8 * 0.25, abs=0.001)


def test_speech_defaults_and_errors(client, fake):
    r = client.post("/v1/audio/speech", json={"input": "Hi there friend.", "speed": 0})
    assert r.status_code == 200 and fake.calls[-1][2:] == ("af_heart", 1.0), "Ninjy may send speed 0 and no voice"
    for body, param in [({"input": "x", "voice": "zf_xiaobei"}, "voice"), ({"input": "  "}, "input"),
                        ({"input": "x", "response_format": "mp3"}, "response_format"),
                        ({"input": "x", "model": "gpt-4o-mini-tts"}, "model"), ({}, "input")]:
        r = client.post("/v1/audio/speech", json=body)
        assert r.status_code == 400 and r.json()["error"]["param"] == param, (body, r.text)


def test_speech_wav_header(client):
    r = client.post("/v1/audio/speech", json={"input": "Hello world.", "response_format": "wav"})
    with wave.open(io.BytesIO(r.content)) as w:
        assert (w.getframerate(), w.getnchannels(), w.getsampwidth()) == (24000, 1, 2)


def test_split_sentences():
    assert split_sentences("Hi. I am here!\nNew line") == ["Hi. I am here!", "New line"]
    assert split_sentences("  ") == []


def test_ogg_check_rejects_truncated_stream():
    enc = audio.OggOpusEncoder()
    ogg = enc.add(np.zeros(48000, dtype=np.float32)) + enc.finish()
    assert ogg_duration(ogg) == pytest.approx(2.0)
    assert ogg_duration(ogg[:-10]) is None


@pytest.mark.skipif(os.environ.get("MLX_SPEECH_REAL") != "1", reason="set MLX_SPEECH_REAL=1 to load the real models")
def test_real_models_round_trip():
    eng = Engines()
    with TestClient(create_app(eng)) as c:
        r = c.post("/v1/audio/speech", json={"input": "Please schedule the deployment for Thursday.",
                                             "response_format": "opus"})
        assert r.status_code == 200 and ogg_duration(r.content) > 1
        t = c.post("/v1/audio/transcriptions", files={"file": ("c.ogg", r.content, "audio/ogg")},
                   data={"language": "en", "response_format": "verbose_json"}).json()
        assert "thursday" in t["text"].lower() and t["language"] == "en"


def test_long_espeak_data_path_gets_a_short_copy(tmp_path):
    short = tmp_path / "data"
    short.mkdir()
    assert short_espeak_data_path(str(short)) == str(short)
    deep = tmp_path / ("x" * 60) / ("y" * 60) / ("z" * 60) / "espeak-ng-data"
    deep.mkdir(parents=True)
    (deep / "phontab").write_bytes(b"tab")
    (deep / "phondata").write_bytes(b"data")
    cache = tmp_path / "c"
    cache.mkdir()
    copy = short_espeak_data_path(str(deep), cache_dir=str(cache))
    assert len(os.path.realpath(copy)) <= ESPEAK_PATH_LIMIT and not Path(copy).is_symlink()
    assert (Path(copy) / "phontab").read_bytes() == b"tab"
    assert short_espeak_data_path(str(deep), cache_dir=str(cache)) == copy, "reused while the source is unchanged"
