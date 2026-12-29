#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="$ROOT_DIR/config/llama.env"
HOST_ENV_FILE="$ROOT_DIR/config/llama.env.$(hostname -s)"
CONFIG_FILE="$ROOT_DIR/config/llama-swap.yaml"
REBUILD_SCRIPT="$ROOT_DIR/scripts/rebuild-llama-swap-config.sh"
SWAP_BIN="$ROOT_DIR/bin/llama-swap"

if [[ -f "$ENV_FILE" ]]; then
    set -a
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    set +a
fi
if [[ -f "$HOST_ENV_FILE" ]]; then
    set -a
    # shellcheck disable=SC1090
    source "$HOST_ENV_FILE"
    set +a
fi

: "${LLAMA_SWAP_HOST:=0.0.0.0}"
: "${LLAMA_SWAP_PORT:=11434}"
: "${LLAMA_SWAP_START_PORT:=10001}"
: "${LLAMA_SWAP_HEALTH_TIMEOUT:=300}"
: "${LLAMA_SERVER_CTX_SIZE:=20480}"
: "${LLAMA_SERVER_BATCH_SIZE:=2048}"
: "${LLAMA_SERVER_UBATCH_SIZE:=2048}"
: "${LLAMA_SERVER_CACHE_TYPE_K:=q4_0}"
: "${LLAMA_SERVER_CACHE_TYPE_V:=q4_0}"
: "${LLAMA_SERVER_CACHE_RAM:=-1}"
: "${LLAMA_SERVER_CACHE_REUSE:=256}"
: "${LLAMA_SERVER_GPU_LAYERS:=all}"
: "${LLAMA_SERVER_FLASH_ATTN:=auto}"
: "${LLAMA_SERVER_IMAGE_MIN_TOKENS:=1024}"
: "${LLAMA_SERVER_IMAGE_MAX_TOKENS:=}"
: "${LLAMA_SERVER_PARALLEL:=2}"
: "${LLAMA_SERVER_POLL:=50}"
: "${LLAMA_SERVER_IDLE_SECONDS:=600}"
: "${LLAMA_SERVER_EXTRA_ARGS:=}"
: "${LLAMA_SWAP_EXTRA_ARGS:=}"

export LLAMA_SWAP_HOST
export LLAMA_SWAP_PORT
export LLAMA_SWAP_START_PORT
export LLAMA_SWAP_HEALTH_TIMEOUT
export LLAMA_SERVER_CTX_SIZE
export LLAMA_SERVER_BATCH_SIZE
export LLAMA_SERVER_UBATCH_SIZE
export LLAMA_SERVER_CACHE_TYPE_K
export LLAMA_SERVER_CACHE_TYPE_V
export LLAMA_SERVER_CACHE_RAM
export LLAMA_SERVER_CACHE_REUSE
export LLAMA_SERVER_GPU_LAYERS
export LLAMA_SERVER_FLASH_ATTN
export LLAMA_SERVER_IMAGE_MIN_TOKENS
export LLAMA_SERVER_IMAGE_MAX_TOKENS
export LLAMA_SERVER_PARALLEL
export LLAMA_SERVER_POLL
export LLAMA_SERVER_IDLE_SECONDS
export LLAMA_SERVER_EXTRA_ARGS

[[ -x "$REBUILD_SCRIPT" ]] || { echo "Missing config rebuild script: $REBUILD_SCRIPT" >&2; exit 1; }
[[ -x "$SWAP_BIN" ]] || { echo "Missing llama-swap binary: $SWAP_BIN" >&2; exit 1; }

mkdir -p "$ROOT_DIR/logs"
"$REBUILD_SCRIPT"

extra_args=()
if [[ -n "$LLAMA_SWAP_EXTRA_ARGS" ]]; then
    read -r -a extra_args <<<"$LLAMA_SWAP_EXTRA_ARGS"
fi

exec "$SWAP_BIN" \
    --config "$CONFIG_FILE" \
    --listen "${LLAMA_SWAP_HOST}:${LLAMA_SWAP_PORT}" \
    --watch-config \
    "${extra_args[@]}"
