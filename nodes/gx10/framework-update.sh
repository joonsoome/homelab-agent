#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$ROOT_DIR/config"
SCRIPTS_DIR="$ROOT_DIR/scripts"
SERVICE_DIR="$ROOT_DIR/systemd"
LOG_DIR="$ROOT_DIR/logs"
BIN_DIR="$ROOT_DIR/bin"
USER_UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
USER_NAME="${USER:-$(id -un)}"
ENV_FILE="$CONFIG_DIR/llama.env"
HOST_ENV_FILE="$CONFIG_DIR/llama.env.$(hostname -s)"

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
REPO_URL="${LLAMA_CPP_REPO_URL:-https://github.com/ggml-org/llama.cpp.git}"

DRY_RUN=0
TARGET_NODE="local"
DO_DEPS=0
DO_PULL=0
DO_BUILD=0
DO_SWAP=0
DO_CONFIG=0
DO_SERVICE=0
DO_RESTART=0
DO_STATUS=0
REMOTE_SSH_USER="${FRAMEWORK_UPDATE_SSH_USER:-bear8203}"
REMOTE_GX10_HOST="${FRAMEWORK_UPDATE_GX10_HOST:-gx10-1-qsfp.local}"
REMOTE_GX10_2_HOST="${FRAMEWORK_UPDATE_GX10_2_HOST:-192.168.0.131}"

LOG_FILE=""

usage() {
    cat <<'EOF'
Usage: ./framework-update.sh [options]

Modes:
  (no args)      Full framework refresh (pull/build/llama-swap/config/service)
  --node2        Run on the gx10-2 node
  --node NODE    Run on local, gx10, or user@host target
  --deps         Install missing dependencies when possible
  --pull         Git pull only
  --build        Build llama.cpp only
  --swap         Update/install llama-swap only
  --config       Regenerate llama-swap config only
  --service      Install or refresh user services only
  --restart      Restart user services
  --status       Print versions, binary paths, service status, listening ports
  --dry-run      Show what would be done without changing anything
  -h, --help     Show this help
EOF
}

timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

log() {
    printf '[%s] %s\n' "$(timestamp)" "$*"
}

die() {
    log "ERROR: $*"
    exit 1
}

run() {
    log "+ $*"
    if (( DRY_RUN )); then
        return 0
    fi
    "$@"
}

have_cmd() {
    command -v "$1" >/dev/null 2>&1
}

current_host() {
    hostnamectl --static 2>/dev/null || hostname 2>/dev/null || printf '%s\n' unknown
}

normalize_target_node() {
    case "$1" in
        gx10-2|node2)
            printf '%s\n' node2
            ;;
        *)
            printf '%s\n' "$1"
            ;;
    esac
}

is_local_target() {
    local host
    host="$(current_host)"
    case "$TARGET_NODE" in
        local|localhost|"") return 0 ;;
        "$host") return 0 ;;
        gx10)
            [[ "$host" == "gx10" ]]
            return
            ;;
        node2)
            [[ "$host" == "gx10-2" ]]
            return
            ;;
    esac
    return 1
}

ssh_target_for_node() {
    case "$TARGET_NODE" in
        local|localhost|"") return 1 ;;
        gx10)
            printf '%s@%s\n' "$REMOTE_SSH_USER" "$REMOTE_GX10_HOST"
            return 0
            ;;
        node2)
            printf '%s@%s\n' "$REMOTE_SSH_USER" "$REMOTE_GX10_2_HOST"
            return 0
            ;;
        *@*)
            printf '%s\n' "$TARGET_NODE"
            return 0
            ;;
        *)
            printf '%s@%s\n' "$REMOTE_SSH_USER" "$TARGET_NODE"
            return 0
            ;;
    esac
}

build_forwarded_args() {
    local -a argv=("$@")
    local -a forwarded=()
    local i arg

    for ((i=0; i<${#argv[@]}; i++)); do
        arg="${argv[i]}"
        case "$arg" in
            --node2)
                continue
                ;;
            --node)
                ((i++))
                continue
                ;;
            --node=*)
                continue
                ;;
        esac
        forwarded+=("$arg")
    done

    printf '%s\n' "${forwarded[@]}"
}

delegate_remote() {
    local ssh_target remote_cmd quoted_args
    local -a forwarded=()
    local arg

    ssh_target="$(ssh_target_for_node)" || return 1

    while IFS= read -r arg; do
        [[ -n "$arg" ]] || continue
        forwarded+=("$arg")
    done < <(build_forwarded_args "$@")

    printf -v quoted_args '%q ' "${forwarded[@]}"
    remote_cmd="cd $(printf '%q' "$ROOT_DIR") && ./framework-update.sh ${quoted_args% }"

    if (( DRY_RUN )); then
        log "Would delegate to $ssh_target"
        log "Remote command: $remote_cmd"
        return 0
    fi

    run ssh -tt "$ssh_target" "$remote_cmd"
}

open_log() {
    mkdir -p "$LOG_DIR"
    LOG_FILE="$LOG_DIR/update-$(date +%Y%m%d-%H%M%S).log"
    exec > >(tee -a "$LOG_FILE") 2>&1
    log "Logging to $LOG_FILE"
}

ensure_dirs() {
    mkdir -p "$ROOT_DIR" "$CONFIG_DIR" "$SCRIPTS_DIR" "$SERVICE_DIR" "$LOG_DIR" "$BIN_DIR" "$ROOT_DIR/models"
}

ensure_aarch64() {
    local arch
    arch="$(uname -m)"
    case "$arch" in
        aarch64|arm64) ;;
        *)
            die "This stack is intended for aarch64/arm64. Detected: $arch"
            ;;
    esac
}

detect_cuda_compiler() {
    local preferred="" current=""
    local -a candidates=(
        /usr/local/cuda/bin/nvcc
    )

    for candidate in "${candidates[@]}"; do
        if [[ -x "$candidate" ]]; then
            preferred="$candidate"
            break
        fi
    done

    current="$(command -v nvcc || true)"
    LLAMA_CUDA_COMPILER=""

    if [[ -n "$preferred" ]]; then
        if [[ -z "$current" ]]; then
            LLAMA_CUDA_COMPILER="$preferred"
        elif [[ "$(readlink -f "$current")" != "$(readlink -f "$preferred")" ]]; then
            LLAMA_CUDA_COMPILER="$preferred"
        fi
    fi
}

detect_cmake_generator() {
    local cache_generator cache_file="${BUILD_DIR}/CMakeCache.txt"

    if [[ -n "${LLAMA_CPP_CMAKE_GENERATOR:-}" ]]; then
        printf '%s\n' "$LLAMA_CPP_CMAKE_GENERATOR"
        return 0
    fi

    if [[ -f "$cache_file" ]]; then
        cache_generator="$(grep -E '^CMAKE_GENERATOR:INTERNAL=' "$cache_file" 2>/dev/null | tail -n1 | cut -d= -f2- || true)"
        if [[ -n "$cache_generator" ]]; then
            printf '%s\n' "$cache_generator"
            return 0
        fi
    fi

    printf '%s\n' 'Unix Makefiles'
}

ensure_repo() {
    if [[ -d "$REPO_DIR/.git" ]]; then
        return 0
    fi
    run git clone "$REPO_URL" "$REPO_DIR"
}

ensure_linger() {
    local linger_file="/var/lib/systemd/linger/$USER_NAME"

    if [[ -f "$linger_file" ]]; then
        log "User lingering already enabled for $USER_NAME ($linger_file)."
        return 0
    fi

    if ! have_cmd sudo; then
        die "sudo is required to enable user lingering for boot persistence."
    fi

    run sudo install -D -o root -g root -m 0644 /dev/null "$linger_file"
    log "Enabled user lingering via $linger_file."
}

ensure_deps() {
    local -a packages=(git build-essential cmake ninja-build pkg-config ccache curl jq ca-certificates tar gzip shellcheck python3-yaml)
    local -a missing=()
    local pkg

    for pkg in "${packages[@]}"; do
        if ! dpkg -s "$pkg" >/dev/null 2>&1; then
            missing+=("$pkg")
        fi
    done

    if ((${#missing[@]} == 0)); then
        log "All requested dependency packages are already installed."
        return 0
    fi

    if ! have_cmd sudo; then
        die "sudo is required to install missing packages: ${missing[*]}"
    fi

    run sudo apt-get update
    run sudo apt-get install -y "${missing[@]}"
}

pull_repo() {
    ensure_repo
    run git -C "$REPO_DIR" fetch --tags origin
    run git -C "$REPO_DIR" pull --ff-only
}

build_llama_cpp() {
    local jobs nvcc_path cmake_generator
    local -a cmake_args

    ensure_repo

    nvcc_path="$(command -v nvcc || true)"
    if [[ -z "$nvcc_path" ]] && [[ ! -x /usr/local/cuda/bin/nvcc ]]; then
        die "CUDA toolkit compiler (nvcc) was not found. Install CUDA first."
    fi

    detect_cuda_compiler
    cmake_generator="$(detect_cmake_generator)"

    jobs="$(nproc)"
    cmake_args=(
        -S "$REPO_DIR"
        -B "$BUILD_DIR"
        -G "$cmake_generator"
        -DCMAKE_BUILD_TYPE=Release
        -DGGML_CUDA=ON
        -DGGML_CUDA_GRAPHS=ON
        -DGGML_NATIVE=ON
        -DGGML_RPC=OFF
        -DGGML_CUDA_FA_ALL_QUANTS=OFF
        -DGGML_OPENMP=ON
        -DLLAMA_BUILD_TESTS=OFF
        -DLLAMA_BUILD_EXAMPLES=OFF
        -DLLAMA_BUILD_SERVER=ON
        -DLLAMA_OPENSSL=OFF
        -DCMAKE_CUDA_ARCHITECTURES="${LLAMA_CUDA_ARCH:-121a-real}"
    )

    if have_cmd ccache; then
        cmake_args+=(
            -DCMAKE_C_COMPILER_LAUNCHER=ccache
            -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
            -DCMAKE_CUDA_COMPILER_LAUNCHER=ccache
        )
    fi

    if [[ -n "${LLAMA_CUDA_COMPILER:-}" ]]; then
        cmake_args+=(-DCMAKE_CUDA_COMPILER="$LLAMA_CUDA_COMPILER")
    fi

    if [[ "${LLAMA_ENABLE_CURL:-0}" == "1" ]]; then
        cmake_args+=(-DLLAMA_OPENSSL=ON -DLLAMA_CURL=ON)
    fi

    if [[ "${LLAMA_ENABLE_RPC:-0}" == "1" ]]; then
        cmake_args+=(-DGGML_RPC=ON)
    fi

    if [[ "${LLAMA_ENABLE_FA_ALL_QUANTS:-0}" == "1" ]]; then
        cmake_args+=(-DGGML_CUDA_FA_ALL_QUANTS=ON)
    fi

    log "Using LLAMA_CUDA_ARCH=${LLAMA_CUDA_ARCH:-121a-real}"
    log "Using CMake generator: $cmake_generator"
    if [[ -n "${LLAMA_CUDA_COMPILER:-}" ]]; then
        log "Using explicit CUDA compiler: $LLAMA_CUDA_COMPILER"
    else
        log "Using CUDA compiler from PATH/autodiscovery."
    fi

    run cmake "${cmake_args[@]}"
    run cmake --build "$BUILD_DIR" --config Release --target llama-server -j"$jobs"

    if (( ! DRY_RUN )); then
        [[ -x "$BUILD_DIR/bin/llama-server" ]] || die "Expected llama-server at $BUILD_DIR/bin/llama-server after build."
    fi
}

install_swap() {
    local api_url release_json tag asset_name asset_url tmpdir

    have_cmd curl || die "curl is required for llama-swap installation."
    have_cmd jq || die "jq is required for llama-swap installation."
    have_cmd tar || die "tar is required for llama-swap installation."

    api_url="https://api.github.com/repos/mostlygeek/llama-swap/releases/latest"

    if (( DRY_RUN )); then
        log "Would query $api_url and install the latest linux_arm64 llama-swap binary into $BIN_DIR/llama-swap"
        return 0
    fi

    release_json="$(curl -fsSL "$api_url")"
    tag="$(jq -r '.tag_name' <<<"$release_json")"
    asset_name="$(jq -r '.assets[] | select(.name | test("linux_arm64")) | .name' <<<"$release_json" | head -n1)"
    asset_url="$(jq -r '.assets[] | select(.name | test("linux_arm64")) | .browser_download_url' <<<"$release_json" | head -n1)"

    [[ -n "$tag" && "$tag" != "null" ]] || die "Failed to resolve llama-swap release tag."
    [[ -n "$asset_name" && "$asset_name" != "null" ]] || die "Failed to resolve llama-swap linux_arm64 asset."
    [[ -n "$asset_url" && "$asset_url" != "null" ]] || die "Failed to resolve llama-swap asset URL."

    tmpdir="$(mktemp -d)"

    log "Installing llama-swap release $tag from $asset_name"
    curl -fsSL -o "$tmpdir/llama-swap.tgz" "$asset_url"
    tar -xzf "$tmpdir/llama-swap.tgz" -C "$tmpdir"
    install -m 0755 "$tmpdir/llama-swap" "$BIN_DIR/llama-swap"
    printf '%s\n' "$tag" > "$BIN_DIR/llama-swap.version"
    rm -rf "$tmpdir"
}

regenerate_config() {
    [[ -x "$SCRIPTS_DIR/rebuild-llama-swap-config.sh" ]] || die "Missing config generator: $SCRIPTS_DIR/rebuild-llama-swap-config.sh"
    run "$SCRIPTS_DIR/rebuild-llama-swap-config.sh"
}

install_service() {
    mkdir -p "$USER_UNIT_DIR"
    run install -m 0644 "$SERVICE_DIR/llama-swap.service" "$USER_UNIT_DIR/llama-swap.service"
    ensure_linger
    run systemctl --user daemon-reload
    run systemctl --user enable --now llama-swap.service
}

restart_service() {
    if (( DRY_RUN )); then
        log "Would restart user service llama-swap.service"
        return 0
    fi

    systemctl --user daemon-reload
    if systemctl --user is-enabled --quiet llama-swap.service || systemctl --user is-active --quiet llama-swap.service; then
        systemctl --user restart llama-swap.service
    else
        log "llama-swap.service is installed but not enabled. Skipping implicit start."
    fi
}

print_summary() {
    local repo_commit server_bin swap_bin host_hint port_hint

    repo_commit="missing"
    server_bin="missing"
    swap_bin="missing"

    if [[ -d "$REPO_DIR/.git" ]]; then
        repo_commit="$(git -C "$REPO_DIR" rev-parse --short=12 HEAD 2>/dev/null || echo missing)"
    fi
    if [[ -n "${LLAMA_SERVER_BIN:-}" && -x "${LLAMA_SERVER_BIN:-}" ]]; then
        server_bin="$LLAMA_SERVER_BIN"
    elif [[ -x "$BUILD_DIR/bin/llama-server" ]]; then
        server_bin="$BUILD_DIR/bin/llama-server"
    fi
    if [[ -x "$BIN_DIR/llama-swap" ]]; then
        swap_bin="$BIN_DIR/llama-swap"
    fi

    host_hint="${LLAMA_SWAP_HOST:-0.0.0.0}"
    port_hint="${LLAMA_SWAP_PORT:-11434}"
    if [[ "$host_hint" == "0.0.0.0" ]]; then
        host_hint="HOST"
    fi

    cat <<EOF

Summary
  llama.cpp commit : $repo_commit
  llama-server     : $server_bin
  llama-swap       : $swap_bin
  repo path        : $REPO_DIR
  models dir       : $ROOT_DIR/models
  UI URL           : http://$host_hint:$port_hint/ui
  API base         : http://$host_hint:$port_hint/v1
  log file         : ${LOG_FILE:-"(none)"}
EOF
}

print_status() {
    [[ -x "$SCRIPTS_DIR/status.sh" ]] || die "Missing status helper: $SCRIPTS_DIR/status.sh"
    run "$SCRIPTS_DIR/status.sh"
}

parse_args() {
    if (($# == 0)); then
        DO_PULL=1
        DO_BUILD=1
        DO_SWAP=1
        DO_CONFIG=1
        DO_SERVICE=1
        return 0
    fi

    while (($# > 0)); do
        case "$1" in
            --node2)
                TARGET_NODE="node2"
                ;;
            --node)
                shift
                [[ $# -gt 0 ]] || die "--node requires a value"
                TARGET_NODE="$(normalize_target_node "$1")"
                ;;
            --deps) DO_DEPS=1 ;;
            --pull) DO_PULL=1 ;;
            --build) DO_BUILD=1 ;;
            --swap) DO_SWAP=1 ;;
            --config) DO_CONFIG=1 ;;
            --service) DO_SERVICE=1 ;;
            --restart) DO_RESTART=1 ;;
            --status) DO_STATUS=1 ;;
            --dry-run) DRY_RUN=1 ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "Unknown argument: $1"
                ;;
        esac
        shift
    done
}

main() {
    local -a original_args=("$@")

    parse_args "$@"
    if ! is_local_target; then
        delegate_remote "${original_args[@]}"
        return 0
    fi

    open_log
    ensure_dirs
    ensure_aarch64

    log "Root directory: $ROOT_DIR"
    log "Dry run mode: $DRY_RUN"

    (( DO_DEPS )) && ensure_deps
    (( DO_PULL )) && pull_repo
    (( DO_BUILD )) && build_llama_cpp
    (( DO_SWAP )) && install_swap
    (( DO_CONFIG )) && regenerate_config
    (( DO_SERVICE )) && install_service
    if (( DO_BUILD || DO_SWAP || DO_RESTART )); then
        restart_service
    fi
    (( DO_STATUS )) && print_status

    print_summary
}

main "$@"
