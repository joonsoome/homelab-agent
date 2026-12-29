#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN_DIR="$ROOT_DIR/bin"
ENV_FILE="$ROOT_DIR/config/llama.env"
HOST_ENV_FILE="$ROOT_DIR/config/llama.env.$(hostname -s)"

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

REPO_DIR="${LLAMA_CPP_REPO_DIR:-$ROOT_DIR/repo}"
BUILD_DIR="${LLAMA_CPP_BUILD_DIR:-$REPO_DIR/build}"

: "${LLAMA_SWAP_HOST:=0.0.0.0}"
: "${LLAMA_SWAP_PORT:=11434}"
SERVER_BIN="${LLAMA_SERVER_BIN:-$BUILD_DIR/bin/llama-server}"

printf 'Architecture: %s\n' "$(uname -m)"
printf 'Root path: %s\n' "$ROOT_DIR"

if [[ -d "$REPO_DIR/.git" ]]; then
    printf 'llama.cpp commit: %s\n' "$(git -C "$REPO_DIR" rev-parse --short=12 HEAD)"
else
    printf 'llama.cpp commit: missing repo\n'
fi

if [[ -x "$SERVER_BIN" ]]; then
    printf 'llama-server: %s\n' "$SERVER_BIN"
    "$SERVER_BIN" --version | sed -n '1,2p'
else
    printf 'llama-server: missing\n'
fi

if [[ -x "$BIN_DIR/llama-swap" ]]; then
    printf 'llama-swap: %s\n' "$BIN_DIR/llama-swap"
    "$BIN_DIR/llama-swap" --version 2>/dev/null | sed -n '1,2p' || true
elif [[ -f "$BIN_DIR/llama-swap.version" ]]; then
    printf 'llama-swap: installed version file only (%s)\n' "$(cat "$BIN_DIR/llama-swap.version")"
else
    printf 'llama-swap: missing\n'
fi

printf '\nUser service:\n'
systemctl --user --no-pager --full status llama-swap.service 2>/dev/null | sed -n '1,20p' || echo 'llama-swap.service is not active.'
printf 'Lingering: %s\n' "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null || echo unknown)"

printf '\nListening ports:\n'
ss -lntp 2>/dev/null | grep -E "LISTEN.+:(11434|1000[0-9]|10[1-9][0-9]{2})\\b" || echo 'No llama-swap/llama-server listening ports detected.'

printf '\nAPI probe:\n'
curl -fsS "http://127.0.0.1:${LLAMA_SWAP_PORT}/v1/models" 2>/dev/null | jq . || echo 'llama-swap API not responding on localhost.'
