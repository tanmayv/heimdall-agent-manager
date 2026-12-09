"""OpenAI-compatible HTTP surface, shaped for Ninjy's speech adapter (src/lib/speech/provider.odin).

GET  /health                    200 once the models are loaded
GET  /v1/models                 {"data": [{id, task, voices?}]}  (Ninjy health + model/voice discovery)
GET  /v1/audio/voices           {"voices": [{id, name}]}
POST /v1/audio/transcriptions   multipart file/model/language/response_format(json|verbose_json|text)
POST /v1/audio/speech           JSON model/input/voice/speed/response_format(pcm|opus|wav), streamed
"""

from __future__ import annotations

import struct
from contextlib import asynccontextmanager

from fastapi import FastAPI, File, Form, Request, UploadFile
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse, PlainTextResponse, StreamingResponse
from pydantic import BaseModel

from . import audio
from .engines import split_sentences

MAX_UPLOAD = 25 * 1024 * 1024  # Ninjy never sends more (provider.odin)
MAX_INPUT_CHARS = 4096
STT_ALIASES = {"whisper-1"}
TTS_ALIASES = {"tts-1", "tts-1-hd", "kokoro"}


def _error(status: int, message: str, param: str | None = None) -> JSONResponse:
    return JSONResponse(status_code=status, content={"error": {
        "message": message, "type": "invalid_request_error" if status < 500 else "server_error",
        "param": param, "code": None}})


class SpeechRequest(BaseModel):
    model: str = ""
    input: str
    voice: str = ""
    speed: float | None = None
    response_format: str = "pcm"
    # Ninjy may pass extra provider fields; they are accepted and ignored.
    model_config = {"extra": "allow"}


def create_app(engines, load: bool = True) -> FastAPI:
    """`engines` is engines.Engines or a test double; `load` loads and warms it at startup."""

    @asynccontextmanager
    async def lifespan(_app: FastAPI):
        if load:
            await engines.run(engines.load)
            await engines.run(engines.warmup)
        yield
        close = getattr(engines, "close", None)
        if close:
            close()

    app = FastAPI(title="mlx-speech", lifespan=lifespan, docs_url=None, redoc_url=None)

    @app.exception_handler(RequestValidationError)
    async def _invalid(_req: Request, exc: RequestValidationError):
        first = exc.errors()[0] if exc.errors() else {}
        return _error(400, f"invalid request: {first.get('msg', 'bad input')}",
                      ".".join(str(x) for x in first.get("loc", [])[1:]) or None)

    def stt_model_ok(model: str) -> bool:
        return model in ("", engines.stt_model) or model in STT_ALIASES

    def tts_model_ok(model: str) -> bool:
        return model in ("", engines.tts_model) or model in TTS_ALIASES

    @app.get("/health")
    async def health():
        return {"status": "ok", "stt_model": engines.stt_model, "tts_model": engines.tts_model}

    @app.get("/v1/models")
    async def models():
        return {"object": "list", "data": [
            {"id": engines.stt_model, "object": "model", "owned_by": "mlx-speech",
             "task": "automatic-speech-recognition", "language": ["en"]},
            {"id": engines.tts_model, "object": "model", "owned_by": "mlx-speech",
             "task": "text-to-speech", "language": ["en"], "voices": list(engines.voices)},
        ]}

    @app.get("/v1/audio/voices")
    async def voices():
        return {"voices": [{"id": v, "name": v} for v in engines.voices]}

    @app.post("/v1/audio/transcriptions")
    async def transcriptions(file: UploadFile = File(...), model: str = Form(""), language: str = Form(""),
                             response_format: str = Form("json"), prompt: str = Form(""),
                             temperature: str = Form("")):
        if not stt_model_ok(model):
            return _error(400, f"unknown model {model!r}; this server transcribes with {engines.stt_model}", "model")
        if response_format not in ("json", "verbose_json", "text"):
            return _error(400, f"unsupported response_format {response_format!r}", "response_format")
        data = await file.read(MAX_UPLOAD + 1)
        if len(data) > MAX_UPLOAD:
            return _error(413, "audio file is larger than 25 MiB", "file")
        try:
            pcm = audio.decode_to_mono(data, audio.STT_RATE)
        except audio.UnsupportedAudio as e:
            return _error(400, str(e), "file")
        # Ninjy may send a BCP 47 tag ("en-US"); Whisper takes the primary subtag.
        lang = language.split("-")[0].lower() or None
        result = await engines.run(engines.transcribe, pcm, lang, response_format == "verbose_json")
        if response_format == "text":
            return PlainTextResponse(result.text)
        body = {"text": result.text, "language": result.language}
        if response_format == "verbose_json":
            body.update(task="transcribe", duration=round(result.duration, 3), segments=result.segments)
        return body

    @app.post("/v1/audio/speech")
    async def speech(req: SpeechRequest):
        if not tts_model_ok(req.model):
            return _error(400, f"unknown model {req.model!r}; this server speaks with {engines.tts_model}", "model")
        text = req.input.strip()
        if not text:
            return _error(400, "input is empty", "input")
        if len(text) > MAX_INPUT_CHARS:
            return _error(400, f"input is longer than {MAX_INPUT_CHARS} characters", "input")
        voice = req.voice or engines.default_voice
        if voice not in engines.voices:
            return _error(400, f"unknown voice {voice!r}; see GET /v1/audio/voices", "voice")
        speed = req.speed if req.speed and req.speed > 0 else 1.0
        if not 0.25 <= speed <= 4.0:
            return _error(400, "speed must be between 0.25 and 4.0", "speed")
        fmt = req.response_format.lower()
        if fmt not in ("pcm", "opus", "wav"):
            return _error(400, f"unsupported response_format {fmt!r} (pcm, opus or wav)", "response_format")

        async def chunks():
            # Sentence by sentence, so the first audio leaves before the whole reply is synthesized.
            for sentence in split_sentences(text):
                arrays = await engines.run(lambda s=sentence: list(engines.synthesize(s, voice, speed)))
                for samples in arrays:
                    yield samples

        if fmt == "pcm":
            async def body():
                async for samples in chunks():
                    yield audio.pcm16(samples)
            return StreamingResponse(body(), media_type="audio/pcm",
                                     headers={"X-Sample-Rate": str(audio.TTS_RATE)})
        if fmt == "opus":
            async def body():
                enc = audio.OggOpusEncoder()
                async for samples in chunks():
                    out = enc.add(samples)
                    if out:
                        yield out
                yield enc.finish()
            return StreamingResponse(body(), media_type="audio/ogg")

        pcm = b"".join([audio.pcm16(s) async for s in chunks()])
        header = b"RIFF" + struct.pack("<I", 36 + len(pcm)) + b"WAVEfmt " + struct.pack(
            "<IHHIIHH", 16, 1, 1, audio.TTS_RATE, audio.TTS_RATE * 2, 2, 16) + b"data" + struct.pack("<I", len(pcm))
        return StreamingResponse(iter([header + pcm]), media_type="audio/wav")

    return app
