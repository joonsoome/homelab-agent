#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODELS_DIR="$ROOT_DIR/models"
CONFIG_DIR="$ROOT_DIR/config"
ENV_FILE="$CONFIG_DIR/llama.env"
HOST_ENV_FILE="$CONFIG_DIR/llama.env.$(hostname -s)"
FRAMEWORK_UPDATE="$ROOT_DIR/framework-update.sh"

DRY_RUN=0
RESTART_AFTER=0
TARGET_NODE="local"
REMOTE_SSH_USER="${MODEL_REMOVE_SSH_USER:-bear8203}"
REMOTE_GX10_HOST="${MODEL_REMOVE_GX10_HOST:-gx10-1-qsfp.local}"
REMOTE_GX10_2_HOST="${MODEL_REMOVE_GX10_2_HOST:-192.168.0.131}"
REPO_ID=""
MODEL_DIR_OVERRIDE=""
FORCE=0

usage() {
    cat <<'EOF'
Usage: ./model-remove.sh [options] <huggingface-repo|model-dir>

Examples:
  ./model-remove.sh ggml-org/gemma-3-1b-it-GGUF
  ./model-remove.sh --model-dir gemma-3-1b-it
  ./model-remove.sh --node2 ggml-org/gemma-3-1b-it-GGUF

Options:
  --node2           Run on the gx10-2 node
  --node NODE       Run on local, gx10, or user@host target
  --model-dir NAME  Delete by local directory name only
  --force           Allow deletion when repo metadata lookup is ambiguous
  --restart         Restart llama-swap after config refresh
  --dry-run         Show what would be deleted without changing anything
  -h, --help        Show this help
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

parse_args() {
    while (($# > 0)); do
        case "$1" in
            --node2)
                TARGET_NODE="node2"
                shift
                ;;
            --node)
                [[ $# -ge 2 ]] || die "--node requires a value"
                TARGET_NODE="$(normalize_target_node "$2")"
                shift 2
                ;;
            --model-dir)
                [[ $# -ge 2 ]] || die "--model-dir requires a value"
                MODEL_DIR_OVERRIDE="$2"
                shift 2
                ;;
            --force)
                FORCE=1
                shift
                ;;
            --restart)
                RESTART_AFTER=1
                shift
                ;;
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            -*)
                die "Unknown option: $1"
                ;;
            *)
                if [[ -n "$REPO_ID" ]]; then
                    die "Only one target is accepted."
                fi
                REPO_ID="$1"
                shift
                ;;
        esac
    done

    [[ -n "$REPO_ID" || -n "$MODEL_DIR_OVERRIDE" ]] || die "Provide a Hugging Face repo path or a local model directory."
    if [[ -n "$REPO_ID" && -n "$MODEL_DIR_OVERRIDE" ]]; then
        die "Specify either a Hugging Face repo path or --model-dir, not both."
    fi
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
    remote_cmd="cd $(printf '%q' "$ROOT_DIR") && ./model-remove.sh ${quoted_args% }"

    if (( DRY_RUN )); then
        log "Would delegate to $ssh_target"
        log "Remote command: $remote_cmd"
        return 0
    fi

    run ssh "$ssh_target" "$remote_cmd"
}

load_env() {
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
}

find_targets_by_repo() {
    local repo_id="$1"
    find "$MODELS_DIR" -mindepth 1 -maxdepth 2 -type f -name .llama-model.json -print0 |
        while IFS= read -r -d '' metadata; do
            local dir repo
            dir="$(dirname "$metadata")"
            repo="$(jq -r '.repo_id // empty' "$metadata" 2>/dev/null || true)"
            if [[ "$repo" == "$repo_id" ]]; then
                printf '%s\n' "$dir"
            fi
        done
}

resolve_target_dirs() {
    local -a dirs=()
    local dir

    if [[ -n "$MODEL_DIR_OVERRIDE" ]]; then
        case "$MODEL_DIR_OVERRIDE" in
            ""|.|..|*/*)
                die "Invalid --model-dir value: $MODEL_DIR_OVERRIDE"
                ;;
        esac
        dirs+=("$MODELS_DIR/$MODEL_DIR_OVERRIDE")
    else
        while IFS= read -r dir; do
            [[ -n "$dir" ]] || continue
            dirs+=("$dir")
        done < <(find_targets_by_repo "$REPO_ID")
    fi

    if ((${#dirs[@]} == 0)); then
        die "No matching model directory found."
    fi

    if ((${#dirs[@]} > 1)) && (( ! FORCE )); then
        printf 'Ambiguous matches:\n' >&2
        printf '  %s\n' "${dirs[@]}" >&2
        die "Use --model-dir or --force to remove all matches."
    fi

    printf '%s\n' "${dirs[@]}"
}

remove_local_dir() {
    local dir="$1"
    if [[ ! -e "$dir" ]]; then
        log "Skipping missing path: $dir"
        return 0
    fi

    run rm -rf "$dir"
}

refresh_runtime() {
    if (( DRY_RUN )); then
        log "Would regenerate config."
        if (( RESTART_AFTER )); then
            log "Would restart llama-swap."
        fi
        return 0
    fi

    "$FRAMEWORK_UPDATE" --config
    if (( RESTART_AFTER )); then
        "$FRAMEWORK_UPDATE" --restart
    fi
}

print_summary() {
    local -a targets=("$@")
    cat <<EOF

Summary
  target node : $TARGET_NODE
  removed     : ${targets[*]}
  config      : regenerated
  restart     : $(if (( RESTART_AFTER )); then printf 'requested'; else printf 'skipped'; fi)
EOF
}

main() {
    local -a original_args=("$@")
    local -a targets=()
    local target

    parse_args "$@"
    load_env

    if ! is_local_target; then
        delegate_remote "${original_args[@]}"
        return 0
    fi

    have_cmd jq || die "jq is required"
    have_cmd find || die "find is required"
    [[ -x "$FRAMEWORK_UPDATE" ]] || die "Missing framework updater: $FRAMEWORK_UPDATE"

    if [[ -n "$MODEL_DIR_OVERRIDE" ]]; then
        targets+=("$(printf '%s/%s' "$MODELS_DIR" "$MODEL_DIR_OVERRIDE")")
    else
        while IFS= read -r target; do
            [[ -n "$target" ]] || continue
            targets+=("$target")
        done < <(resolve_target_dirs)
    fi

    log "Target node: $(current_host)"
    if [[ -n "$REPO_ID" ]]; then
        log "Deleting models for repo: $REPO_ID"
    else
        log "Deleting model directory: $MODEL_DIR_OVERRIDE"
    fi

    for target in "${targets[@]}"; do
        remove_local_dir "$target"
    done

    refresh_runtime
    print_summary "${targets[@]}"
}

main "$@"
