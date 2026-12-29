#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODELS_DIR="$ROOT_DIR/models"
CONFIG_DIR="$ROOT_DIR/config"
ENV_FILE="$CONFIG_DIR/llama.env"
HOST_ENV_FILE="$CONFIG_DIR/llama.env.$(hostname -s)"
FRAMEWORK_UPDATE="$ROOT_DIR/framework-update.sh"
DOWNLOADING_MARKER=".llama-model.downloading"

DRY_RUN=0
RESTART_AFTER=1
REVISION="main"
REPO_ID=""
MODEL_DIR_OVERRIDE=""
TARGET_NODE="local"
MODEL_PREFERENCE_OVERRIDE=""
MMPROJ_PREFERENCE_OVERRIDE=""
REMOTE_SSH_USER="${MODEL_DOWNLOAD_SSH_USER:-bear8203}"
REMOTE_GX10_HOST="${MODEL_DOWNLOAD_GX10_HOST:-gx10-1-qsfp.local}"
REMOTE_GX10_2_HOST="${MODEL_DOWNLOAD_GX10_2_HOST:-192.168.0.131}"

usage() {
    cat <<'EOF'
Usage: ./model-download.sh [options] <huggingface-repo>

Examples:
  ./model-download.sh ggml-org/gemma-3-1b-it-GGUF
  ./model-download.sh --revision main unsloth/Qwen2.5-VL-7B-Instruct-GGUF
  ./model-download.sh --node2 unsloth/Qwen2.5-VL-7B-Instruct-GGUF

Options:
  --revision REV    Hugging Face revision to resolve (default: main)
  --model-dir NAME  Override the local directory name under models/
  --model-preference LIST  Override GGUF preference order for this run
  --mmproj-preference LIST Override mmproj preference order for this run
  --node2           Run on the gx10-2 node
  --node NODE       Run on local, gx10, or user@host target
  --no-restart      Skip service restart after config refresh
  --dry-run         Show what would be downloaded without changing anything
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
            --revision)
                [[ $# -ge 2 ]] || die "--revision requires a value"
                REVISION="$2"
                shift 2
                ;;
            --model-dir)
                [[ $# -ge 2 ]] || die "--model-dir requires a value"
                MODEL_DIR_OVERRIDE="$2"
                shift 2
                ;;
            --model-preference)
                [[ $# -ge 2 ]] || die "--model-preference requires a value"
                MODEL_PREFERENCE_OVERRIDE="$2"
                shift 2
                ;;
            --mmproj-preference)
                [[ $# -ge 2 ]] || die "--mmproj-preference requires a value"
                MMPROJ_PREFERENCE_OVERRIDE="$2"
                shift 2
                ;;
            --node2)
                TARGET_NODE="node2"
                shift
                ;;
            --node)
                [[ $# -ge 2 ]] || die "--node requires a value"
                TARGET_NODE="$(normalize_target_node "$2")"
                shift 2
                ;;
            --no-restart)
                RESTART_AFTER=0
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
                    die "Only one Hugging Face repo path is accepted."
                fi
                REPO_ID="$1"
                shift
                ;;
        esac
    done

    [[ -n "$REPO_ID" ]] || die "A Hugging Face repo path is required, for example: ggml-org/gemma-3-1b-it-GGUF"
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
    remote_cmd="cd $(printf '%q' "$ROOT_DIR") && ./model-download.sh ${quoted_args% }"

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
    if [[ -n "$MODEL_PREFERENCE_OVERRIDE" ]]; then
        LLAMA_MODEL_PREFERENCE="$MODEL_PREFERENCE_OVERRIDE"
    fi
    if [[ -n "$MMPROJ_PREFERENCE_OVERRIDE" ]]; then
        LLAMA_MMPROJ_PREFERENCE="$MMPROJ_PREFERENCE_OVERRIDE"
    fi
    : "${LLAMA_MODEL_PREFERENCE:=Q4_K_M,Q5_K_M,Q6_K,IQ4_XS,Q4_K_S,Q5_K_S,Q8_0,BF16,F16,Q4_1,Q4_0,Q3_K_M,Q3_K_S,Q2_K}"
    : "${LLAMA_MMPROJ_PREFERENCE:=F16,BF16,F32}"
}

ensure_requirements() {
    have_cmd curl || die "curl is required"
    have_cmd jq || die "jq is required"
    have_cmd python3 || die "python3 is required"
    [[ -x "$FRAMEWORK_UPDATE" ]] || die "Missing framework updater: $FRAMEWORK_UPDATE"
}

pick_files() {
    local api_json
    local auth_header=()
    if [[ -n "${HF_TOKEN:-}" ]]; then
        auth_header=(-H "Authorization: Bearer ${HF_TOKEN}")
    fi

    api_json="$(curl -fsSL "${auth_header[@]}" "https://huggingface.co/api/models/${REPO_ID}")"

    HF_MODEL_API_JSON="$api_json" python3 - "$REPO_ID" "$REVISION" "$MODEL_DIR_OVERRIDE" "$LLAMA_MODEL_PREFERENCE" "$LLAMA_MMPROJ_PREFERENCE" <<'PY'
import json
import os
import re
import sys
from urllib.parse import quote

repo_id = sys.argv[1]
revision = sys.argv[2]
model_dir_override = sys.argv[3]
model_preference = [item.strip().upper() for item in sys.argv[4].split(",") if item.strip()]
mmproj_preference = [item.strip().upper() for item in sys.argv[5].split(",") if item.strip()]

payload = json.loads(os.environ["HF_MODEL_API_JSON"])
siblings = [entry.get("rfilename", "") for entry in payload.get("siblings", []) if entry.get("rfilename")]


def slugify(value: str) -> str:
    value = value.lower()
    value = re.sub(r"[^a-z0-9]+", "-", value)
    value = re.sub(r"-{2,}", "-", value).strip("-")
    return value or "model"


def strip_repo_suffix(name: str) -> str:
    return re.sub(r"[-_.]?gguf$", "", name, flags=re.IGNORECASE)


def strip_shard_suffix(name: str) -> str:
    return re.sub(r"-\d{5}-of-\d{5}(?=\.gguf$)", "", name, flags=re.IGNORECASE)


def score_name(name: str, preference: list[str]) -> tuple[int, int, str]:
    upper_name = name.upper()
    for idx, token in enumerate(preference):
        pattern = rf"(^|[^A-Z0-9]){re.escape(token)}([^A-Z0-9]|$)"
        if re.search(pattern, upper_name):
            return (0, idx, upper_name)
    return (1, len(preference), upper_name)


ggufs = [path for path in siblings if path.lower().endswith(".gguf")]
templates = [path for path in siblings if path.lower().endswith(".jinja")]
mmproj_candidates = [path for path in ggufs if "mmproj" in path.lower()]
model_candidates = [path for path in ggufs if "mmproj" not in path.lower()]

if not model_candidates:
    raise SystemExit("No GGUF model files found in this repository.")

groups = {}
for path in model_candidates:
    key = strip_shard_suffix(path)
    groups.setdefault(key, []).append(path)

def group_score(group_key: str) -> tuple[int, int, str]:
    name = group_key.rsplit("/", 1)[-1]
    return score_name(name, model_preference)

selected_group = sorted(groups, key=group_score)[0]
selected_files = sorted(groups[selected_group])

def is_first_shard(path: str) -> bool:
    return re.search(r"-0*1-of-0*\d+\.gguf$", path, flags=re.IGNORECASE) is not None

entrypoint = sorted(selected_files, key=lambda path: (0 if is_first_shard(path) else 1, path))[0]

selected_mmproj = None
if mmproj_candidates:
    selected_mmproj = sorted(mmproj_candidates, key=lambda path: score_name(path.rsplit("/", 1)[-1], mmproj_preference))[0]

selected_template = None
if templates:
    selected_template = sorted(templates, key=lambda path: (0 if "chat" in path.lower() or "template" in path.lower() else 1, path))[0]

display_name = strip_repo_suffix(payload.get("id", repo_id).split("/")[-1])
model_dir = model_dir_override or slugify(display_name)

selected_artifacts = list(selected_files)
if selected_mmproj:
    selected_artifacts.append(selected_mmproj)
if selected_template:
    selected_artifacts.append(selected_template)

base_url = f"https://huggingface.co/{repo_id}/resolve/{revision}/"
downloads = []
for path in selected_artifacts:
    encoded = quote(path, safe="/-_.")
    downloads.append({
        "path": path,
        "url": f"{base_url}{encoded}?download=1",
    })

result = {
    "repo_id": repo_id,
    "revision": revision,
    "model_dir": model_dir,
    "display_name": display_name,
    "entrypoint": entrypoint,
    "mmproj": selected_mmproj,
    "chat_template": selected_template,
    "selected_group": selected_group,
    "downloads": downloads,
}

print(json.dumps(result))
PY
}

download_files() {
    local plan_json="$1"
    local model_dir
    local -a auth_header=()

    model_dir="$(jq -r '.model_dir' <<<"$plan_json")"
    [[ -n "$model_dir" && "$model_dir" != "null" ]] || die "Failed to resolve local model directory name."

    if [[ -n "${HF_TOKEN:-}" ]]; then
        auth_header=(-H "Authorization: Bearer ${HF_TOKEN}")
    fi

    run mkdir -p "$MODELS_DIR/$model_dir"
    run touch "$MODELS_DIR/$model_dir/$DOWNLOADING_MARKER"

    while IFS=$'\t' read -r rel_path url; do
        local rel_parent
        local target_dir target_name
        [[ -n "$rel_path" ]] || continue
        rel_parent="$(dirname "$rel_path")"
        target_dir="$MODELS_DIR/$model_dir"
        if [[ "$rel_parent" != "." ]]; then
            target_dir="$MODELS_DIR/$model_dir/$rel_parent"
            run mkdir -p "$target_dir"
        fi
        log "Downloading $rel_path"
        if (( DRY_RUN )); then
            continue
        fi
        target_name="$(basename "$rel_path")"
        if have_cmd aria2c; then
            local aria2_connections="${MODEL_DOWNLOAD_ARIA2_CONNECTIONS:-8}"
            local aria2_split_size="${MODEL_DOWNLOAD_ARIA2_SPLIT_SIZE:-1M}"
            local -a aria2_args=(-c -x "$aria2_connections" -s "$aria2_connections" -k "$aria2_split_size" --allow-overwrite=true --auto-file-renaming=false --dir "$target_dir" --out "$target_name")
            if [[ -n "${HF_TOKEN:-}" ]]; then
                aria2_args+=(--header "Authorization: Bearer ${HF_TOKEN}")
            fi
            aria2c "${aria2_args[@]}" "$url"
        else
            curl -fL --retry 5 -C - "${auth_header[@]}" -o "$MODELS_DIR/$model_dir/$rel_path" "$url"
        fi
    done < <(jq -r '.downloads[] | [.path, .url] | @tsv' <<<"$plan_json")

    if (( DRY_RUN )); then
        return 0
    fi

        jq -n \
        --arg repo_id "$(jq -r '.repo_id' <<<"$plan_json")" \
        --arg revision "$(jq -r '.revision' <<<"$plan_json")" \
        --arg display_name "$(jq -r '.display_name' <<<"$plan_json")" \
        --arg model_dir "$model_dir" \
        --arg entrypoint "$(jq -r '.entrypoint' <<<"$plan_json")" \
        --arg mmproj "$(jq -r '.mmproj // empty' <<<"$plan_json")" \
        --arg chat_template "$(jq -r '.chat_template // empty' <<<"$plan_json")" \
        --arg selected_group "$(jq -r '.selected_group' <<<"$plan_json")" \
        --arg downloaded_at "$(date -Iseconds)" \
        '
        {
          repo_id: $repo_id,
          revision: $revision,
          display_name: $display_name,
          model_dir: $model_dir,
          entrypoint: $entrypoint,
          mmproj: (if $mmproj == "" then null else $mmproj end),
          chat_template: (if $chat_template == "" then null else $chat_template end),
          selected_group: $selected_group,
          downloaded_at: $downloaded_at
        }' > "$MODELS_DIR/$model_dir/.llama-model.json"

    rm -f "$MODELS_DIR/$model_dir/$DOWNLOADING_MARKER"
}

refresh_runtime() {
    if (( DRY_RUN )); then
        log "Would regenerate config and refresh the service state."
        return 0
    fi

    "$FRAMEWORK_UPDATE" --config
    if (( RESTART_AFTER )); then
        "$FRAMEWORK_UPDATE" --restart
    fi
}

print_summary() {
    local plan_json="$1"
    local model_dir
    model_dir="$(jq -r '.model_dir' <<<"$plan_json")"

    cat <<EOF

Summary
  repo          : $(jq -r '.repo_id' <<<"$plan_json")
  revision      : $(jq -r '.revision' <<<"$plan_json")
  local dir      : $MODELS_DIR/$model_dir
  model file     : $(jq -r '.entrypoint' <<<"$plan_json")
  mmproj         : $(jq -r '.mmproj // "none"' <<<"$plan_json")
  chat template  : $(jq -r '.chat_template // "model metadata/default"' <<<"$plan_json")
  config refresh : automatic
  service refresh: $(if (( RESTART_AFTER )); then printf 'automatic-if-enabled'; else printf 'skipped'; fi)
EOF
}

main() {
    local -a original_args=("$@")
    local plan_json

    parse_args "$@"
    load_env

    if ! is_local_target; then
        delegate_remote "${original_args[@]}"
        return 0
    fi

    ensure_requirements

    log "Target node: $(current_host)"
    log "Selecting model artifacts for $REPO_ID at revision $REVISION"
    plan_json="$(pick_files)"
    log "Selected GGUF entrypoint: $(jq -r '.entrypoint' <<<"$plan_json")"
    log "Selected mmproj: $(jq -r '.mmproj // "none"' <<<"$plan_json")"
    log "Selected jinja template: $(jq -r '.chat_template // "none"' <<<"$plan_json")"

    download_files "$plan_json"
    refresh_runtime
    print_summary "$plan_json"
}

main "$@"
