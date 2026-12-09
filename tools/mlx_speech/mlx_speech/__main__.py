"""mlx-speech command line.

  python -m mlx_speech serve [--listen HOST:PORT ...]   serve the OpenAI-compatible API
  python -m mlx_speech pull-models                     download both models into the HF cache
  python -m mlx_speech smoke --url http://127.0.0.1:PORT  check a running server, print latencies

`serve` listens on 127.0.0.1:$PORT (the port a Ninjy app process is given) plus every
address in MLX_SPEECH_EXTRA_LISTEN (comma separated), e.g. a fixed loopback port that
another hub's bridge reaches with "Bridge and port".
"""

from __future__ import annotations

import argparse
import json
import os
import socket
import sys
import time
import urllib.request
import uuid


def _bind(addr: str) -> socket.socket:
    host, _, port = addr.rpartition(":")
    if not host or not port.isdigit():
        sys.exit(f"mlx-speech: bad listen address {addr!r} (want HOST:PORT)")
    sock = socket.socket(socket.AF_INET6 if ":" in host else socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        sock.bind((host.strip("[]"), int(port)))
    except OSError as e:
        sys.exit(f"mlx-speech: cannot listen on {addr}: {e.strerror} (is another speech server running?)")
    sock.listen(128)
    return sock


def serve(args) -> None:
    import uvicorn

    from .app import create_app
    from .engines import from_env

    listen = list(args.listen or [])
    if not listen:
        port = os.environ.get("PORT")
        if not port:
            sys.exit("mlx-speech: give --listen HOST:PORT or set PORT")
        listen.append(f"127.0.0.1:{port}")
    listen += [a.strip() for a in os.environ.get("MLX_SPEECH_EXTRA_LISTEN", "").split(",") if a.strip()]
    sockets = [_bind(a) for a in listen]  # bind first: a taken port fails before minutes of model loading
    print(f"mlx-speech: loading models, then serving on {', '.join(listen)}", flush=True)
    config = uvicorn.Config(create_app(from_env()), log_level=os.environ.get("MLX_SPEECH_LOG_LEVEL", "info"),
                            access_log=False, timeout_graceful_shutdown=5)
    uvicorn.Server(config).run(sockets=sockets)


def pull_models(_args) -> None:
    os.environ["HF_HUB_OFFLINE"] = "0"
    from huggingface_hub import snapshot_download

    from .engines import from_env

    from mlx_audio.tts.utils import load_model

    e = from_env()
    print(f"mlx-speech: fetching {e.stt_model}", flush=True)
    print(f"  -> {snapshot_download(e.stt_model)}", flush=True)
    # Kokoro: let mlx-audio fetch exactly the files it loads (weights, config, voices).
    print(f"mlx-speech: fetching {e.tts_model}", flush=True)
    print(f"  -> {load_model(e.tts_model).config.model_path}", flush=True)


def _multipart(fields: dict[str, str], file_name: str, file_type: str, data: bytes) -> tuple[bytes, str]:
    boundary = uuid.uuid4().hex
    out = bytearray()
    for k, v in fields.items():
        out += f'--{boundary}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode()
    out += (f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="{file_name}"\r\n'
            f"Content-Type: {file_type}\r\n\r\n").encode() + data + b"\r\n"
    out += f"--{boundary}--\r\n".encode()
    return bytes(out), f"multipart/form-data; boundary={boundary}"


def _speak(url: str, model: str, voice: str, text: str, fmt: str) -> tuple[bytes, float, float]:
    body = json.dumps({"model": model, "input": text, "voice": voice, "response_format": fmt, "speed": 1.0}).encode()
    req = urllib.request.Request(f"{url}/v1/audio/speech", data=body, headers={"Content-Type": "application/json"})
    start = time.monotonic()
    first = None
    out = bytearray()
    with urllib.request.urlopen(req, timeout=120) as resp:
        while chunk := resp.read1(65536):
            first = first or time.monotonic() - start
            out += chunk
    return bytes(out), first or 0.0, time.monotonic() - start


def smoke(args) -> None:
    url = args.url.rstrip("/")
    with urllib.request.urlopen(f"{url}/v1/models", timeout=10) as resp:
        listing = json.load(resp)
    stt = next(m for m in listing["data"] if m.get("task") == "automatic-speech-recognition")
    tts = next(m for m in listing["data"] if m.get("task") == "text-to-speech")
    voice = "af_heart" if "af_heart" in tts["voices"] else tts["voices"][0]
    text = "Hello! This is the Ninjy speech check. Please confirm the deployment for Thursday at three."
    report = {"models": [stt["id"], tts["id"]], "voices": len(tts["voices"])}

    pcm, first, total = _speak(url, tts["id"], voice, text, "pcm")
    assert pcm and len(pcm) % 2 == 0, "pcm must be whole PCM16 samples"
    report["tts_pcm"] = {"first_audio_ms": round(first * 1000), "total_ms": round(total * 1000),
                         "audio_s": round(len(pcm) / 48000, 2)}
    ogg, first, total = _speak(url, tts["id"], voice, text, "opus")
    assert ogg[:4] == b"OggS", "opus must be an Ogg stream"
    report["tts_opus"] = {"first_audio_ms": round(first * 1000), "total_ms": round(total * 1000), "bytes": len(ogg)}

    body, ctype = _multipart({"model": stt["id"], "language": "en", "response_format": "json"},
                             "clip.ogg", "audio/ogg", ogg)
    req = urllib.request.Request(f"{url}/v1/audio/transcriptions", data=body, headers={"Content-Type": ctype})
    start = time.monotonic()
    with urllib.request.urlopen(req, timeout=120) as resp:
        heard = json.load(resp)
    report["stt"] = {"ms": round((time.monotonic() - start) * 1000), "text": heard["text"],
                     "language": heard.get("language")}
    print(json.dumps(report, indent=2))
    words = {w.strip(".,!?").lower() for w in heard["text"].split()}
    if not {"ninjy", "deployment", "thursday"} & words:
        sys.exit("mlx-speech smoke: the transcript does not match the spoken text")


def main() -> None:
    parser = argparse.ArgumentParser(prog="mlx-speech")
    sub = parser.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("serve")
    p.add_argument("--listen", action="append", help="HOST:PORT (repeatable); default 127.0.0.1:$PORT")
    p.set_defaults(fn=serve)
    sub.add_parser("pull-models").set_defaults(fn=pull_models)
    p = sub.add_parser("smoke")
    p.add_argument("--url", default=f"http://127.0.0.1:{os.environ.get('PORT', '47811')}")
    p.set_defaults(fn=smoke)
    args = parser.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
