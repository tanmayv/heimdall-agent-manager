#!/usr/bin/env bash
# app.sh — entry points of the "Speech (MLX)" Ninjy app (.ninjy/apps/speech-mlx.json).
#
#   tools/mlx_speech/app.sh build         uv sync: the pinned venv in tools/mlx_speech/.venv
#   tools/mlx_speech/app.sh serve         the server on 127.0.0.1:$PORT and MLX_SPEECH_EXTRA_LISTEN
#   tools/mlx_speech/app.sh pull-models   download Whisper + Kokoro into $HF_HOME
#   tools/mlx_speech/app.sh smoke         check the running server ($NINJY_SVC_SPEECH_URL), print latencies
#
# macOS on Apple silicon only (MLX). Needs uv (brew install uv). The models live in the
# app's `models` volume ($HF_HOME); `serve` never downloads (HF_HUB_OFFLINE=1), so run
# pull-models once first. MLX_SPEECH_EXTRA_LISTEN defaults to 127.0.0.1:47811, the fixed
# loopback port another hub's bridge reaches with "Bridge and port"; set it empty to skip.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

[ "$(uname -s)/$(uname -m)" = Darwin/arm64 ] || { echo "mlx-speech: needs macOS on Apple silicon (MLX)" >&2; exit 1; }
UV="$(command -v uv || true)"
[ -n "$UV" ] || for c in /opt/homebrew/bin/uv "$HOME/.local/bin/uv"; do [ -x "$c" ] && UV="$c" && break; done
[ -n "$UV" ] || { echo "mlx-speech: uv not found (brew install uv)" >&2; exit 1; }
export UV_PYTHON_DOWNLOADS=automatic HF_HUB_DISABLE_TELEMETRY=1

py() { exec "$UV" run --frozen --no-dev python -m mlx_speech "$@"; }

case "${1:-}" in
  build) exec "$UV" sync --frozen --no-dev --python 3.12 ;;
  serve)
    : "${HF_HOME:?HF_HOME must be the models volume}"
    export HF_HUB_OFFLINE=1 MLX_SPEECH_EXTRA_LISTEN="${MLX_SPEECH_EXTRA_LISTEN-127.0.0.1:47811}"
    py serve ;;
  pull-models)
    : "${HF_HOME:?HF_HOME must be the models volume}"
    py pull-models ;;
  smoke)
    url="${NINJY_SVC_SPEECH_URL:-http://127.0.0.1:${NINJY_SVC_SPEECH_PORT:-${PORT:-47811}}}"
    py smoke --url "$url" ;;
  *) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
