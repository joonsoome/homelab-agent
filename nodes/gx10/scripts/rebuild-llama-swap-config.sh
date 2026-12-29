#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODELS_DIR="$ROOT_DIR/models"
CONFIG_FILE="$ROOT_DIR/config/llama-swap.yaml"
OVERRIDES_FILE="$ROOT_DIR/config/llama-swap.overrides.yaml"
HOST_OVERRIDES_FILE="$ROOT_DIR/config/llama-swap.$(hostname -s).overrides.yaml"
ENV_FILE="$ROOT_DIR/config/llama.env"
HOST_ENV_FILE="$ROOT_DIR/config/llama.env.$(hostname -s)"
MODEL_METADATA_NAME=".llama-model.json"
MODEL_DOWNLOADING_MARKER=".llama-model.downloading"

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

: "${LLAMA_SWAP_START_PORT:=10001}"
: "${LLAMA_SWAP_HEALTH_TIMEOUT:=300}"
: "${LLAMA_SERVER_IMAGE_MIN_TOKENS:=1024}"
: "${LLAMA_SERVER_IMAGE_MAX_TOKENS:=}"
: "${LLAMA_SERVER_PARALLEL:=2}"
SERVER_BIN="${LLAMA_SERVER_BIN:-$BUILD_DIR/bin/llama-server}"

python3 - "$MODELS_DIR" "$CONFIG_FILE" "$OVERRIDES_FILE" "$HOST_OVERRIDES_FILE" "$SERVER_BIN" "$MODEL_METADATA_NAME" "$MODEL_DOWNLOADING_MARKER" <<'PY'
import os
import json
import re
import shlex
import sys
from pathlib import Path

import yaml

models_dir = Path(sys.argv[1])
config_file = Path(sys.argv[2])
overrides_file = Path(sys.argv[3])
host_overrides_file = Path(sys.argv[4])
server_bin = Path(sys.argv[5])
model_metadata_name = sys.argv[6]
model_downloading_marker = sys.argv[7]


def slugify(value: str) -> str:
    value = value.lower()
    value = re.sub(r"[^a-z0-9]+", "-", value)
    value = re.sub(r"-{2,}", "-", value).strip("-")
    return value or "model"


def deep_merge(base, override):
    if isinstance(base, dict) and isinstance(override, dict):
        merged = dict(base)
        for key, value in override.items():
            if key in merged:
                merged[key] = deep_merge(merged[key], value)
            else:
                merged[key] = value
        return merged
    return override


def load_yaml(path: Path):
    if not path.exists():
        return {}
    data = yaml.safe_load(path.read_text()) or {}
    if not isinstance(data, dict):
        raise SystemExit(f"Overrides file must contain a YAML mapping: {path}")
    return data


def quoted(value: str) -> str:
    if value.startswith("${") and value.endswith("}"):
        return value
    return shlex.quote(value)


def truthy(value: str | None) -> bool:
    if value is None:
        return False
    return value.strip().lower() not in {"", "0", "false", "no", "off"}


def pick_model_and_mmproj(directory: Path):
    ggufs = sorted(p for p in directory.rglob("*.gguf") if p.is_file())
    mmproj = [p for p in ggufs if "mmproj" in p.name.lower()]
    mains = [p for p in ggufs if p not in mmproj]
    if not mains:
        return None, (mmproj[0] if mmproj else None)

    def sort_key(path: Path):
        name = path.name.lower()
        first_shard = re.search(r"(?:^|[-_.])0*1-of-0*\d+\.gguf$", name) is not None
        return (0 if first_shard else 1, len(path.parts), name)

    return sorted(mains, key=sort_key)[0], (sorted(mmproj)[0] if mmproj else None)


def build_cmd(model_path: Path, mmproj_path: Path | None, template_path: Path | None) -> str:
    image_min_tokens = os.environ.get("LLAMA_SERVER_IMAGE_MIN_TOKENS", "").strip()
    image_max_tokens = os.environ.get("LLAMA_SERVER_IMAGE_MAX_TOKENS", "").strip()
    cache_type_k = os.environ.get("LLAMA_SERVER_CACHE_TYPE_K", "").strip()
    cache_type_v = os.environ.get("LLAMA_SERVER_CACHE_TYPE_V", "").strip()
    cache_ram = os.environ.get("LLAMA_SERVER_CACHE_RAM", "").strip()
    cache_reuse = os.environ.get("LLAMA_SERVER_CACHE_REUSE", "").strip()
    parallel = os.environ.get("LLAMA_SERVER_PARALLEL", "").strip()
    parts = [
        str(server_bin),
        "--host", "127.0.0.1",
        "--port", "${PORT}",
        "--model", str(model_path),
        "--ctx-size", "${env.LLAMA_SERVER_CTX_SIZE}",
        "--batch-size", "${env.LLAMA_SERVER_BATCH_SIZE}",
        "--ubatch-size", "${env.LLAMA_SERVER_UBATCH_SIZE}",
    ]
    if cache_type_k:
        parts.extend(["--cache-type-k", cache_type_k])
    if cache_type_v:
        parts.extend(["--cache-type-v", cache_type_v])
    if cache_ram:
        parts.extend(["--cache-ram", cache_ram])
    if cache_reuse:
        parts.extend(["--cache-reuse", cache_reuse])
    parts.extend([
        "--n-gpu-layers", "${env.LLAMA_SERVER_GPU_LAYERS}",
        "--flash-attn", "${env.LLAMA_SERVER_FLASH_ATTN}",
    ])
    if parallel:
        parts.extend(["--parallel", parallel])
    parts.extend([
        "--poll", "${env.LLAMA_SERVER_POLL}",
        "--sleep-idle-seconds", "${env.LLAMA_SERVER_IDLE_SECONDS}",
        "--jinja",
    ])
    if mmproj_path is not None:
        parts.extend(["--mmproj", str(mmproj_path)])
        if image_min_tokens:
            parts.extend(["--image-min-tokens", image_min_tokens])
        if image_max_tokens:
            parts.extend(["--image-max-tokens", image_max_tokens])
    if template_path is not None:
        parts.extend(["--chat-template-file", str(template_path)])
    cmd = " ".join(quoted(part) for part in parts)
    extra = "${env.LLAMA_SERVER_EXTRA_ARGS}"
    return f"{cmd} {extra}".strip()


def make_model_entry(model_id: str, model_path: Path, mmproj_path: Path | None, template_path: Path | None, source_root: Path, display_name: str | None = None, repo_id: str | None = None):
    rel = model_path.relative_to(source_root.parent)
    entry = {
        "cmd": build_cmd(model_path, mmproj_path, template_path),
        "proxy": "http://127.0.0.1:${PORT}",
        "checkEndpoint": "/health",
        "ttl": -1,
        "name": display_name or model_id,
        "description": f"Auto-discovered from {rel}",
    }
    if mmproj_path is not None:
        mmproj_rel = mmproj_path.relative_to(source_root.parent)
        entry["description"] += f" with mmproj {mmproj_rel}"
    if template_path is not None:
        template_rel = template_path.relative_to(source_root.parent)
        entry["description"] += f" and chat template {template_rel}"
    if repo_id:
        entry["description"] += f" (source: {repo_id})"
    return entry


def resolve_optional(base_dir: Path, rel_path: str | None) -> Path | None:
    if not rel_path:
        return None
    candidate = base_dir / rel_path
    return candidate if candidate.exists() else None


def collect_disabled_models(*configs):
    disabled = set()
    for config in configs:
        value = config.get("disabled_models")
        if not value:
            continue
        if not isinstance(value, list):
            raise SystemExit("disabled_models must be a YAML list")
        for model_id in value:
            if not isinstance(model_id, str):
                raise SystemExit("disabled_models entries must be strings")
            disabled.add(model_id)
    return disabled


def load_model_metadata(directory: Path):
    metadata_path = directory / model_metadata_name
    if not metadata_path.exists():
        return None
    data = json.loads(metadata_path.read_text())
    if not isinstance(data, dict):
        return None
    entrypoint = resolve_optional(directory, data.get("entrypoint"))
    if entrypoint is None:
        return None
    chat_template = resolve_optional(directory, data.get("chat_template"))
    if chat_template is None:
        template_candidates = sorted(p for p in directory.rglob("*.jinja") if p.is_file())
        chat_template = template_candidates[0] if template_candidates else None
    return {
        "entrypoint": entrypoint,
        "mmproj": resolve_optional(directory, data.get("mmproj")),
        "chat_template": chat_template,
        "display_name": data.get("display_name"),
        "repo_id": data.get("repo_id"),
    }


used_ids = set()
models = {}


def unique_id(base: str) -> str:
    candidate = base
    index = 2
    while candidate in used_ids:
        candidate = f"{base}-{index}"
        index += 1
    used_ids.add(candidate)
    return candidate


models_dir.mkdir(parents=True, exist_ok=True)

for model_path in sorted(p for p in models_dir.glob("*.gguf") if p.is_file()):
    if "mmproj" in model_path.name.lower():
        continue
    model_id = unique_id(slugify(model_path.stem))
    models[model_id] = make_model_entry(model_id, model_path, None, models_dir)

for directory in sorted(p for p in models_dir.iterdir() if p.is_dir()):
    if (directory / model_downloading_marker).exists():
        continue

    metadata = load_model_metadata(directory)
    if metadata is not None:
        model_path = metadata["entrypoint"]
        mmproj_path = metadata["mmproj"]
        template_path = metadata["chat_template"]
        display_name = metadata["display_name"]
        repo_id = metadata["repo_id"]
    else:
        model_path, mmproj_path = pick_model_and_mmproj(directory)
        template_candidates = sorted(p for p in directory.rglob("*.jinja") if p.is_file())
        template_path = (template_candidates[0] if template_candidates else None)
        display_name = None
        repo_id = None

    if model_path is None:
        continue
    model_id = unique_id(slugify(directory.name))
    models[model_id] = make_model_entry(model_id, model_path, mmproj_path, template_path, models_dir, display_name, repo_id)

generated = {
    "healthCheckTimeout": int(os.environ.get("LLAMA_SWAP_HEALTH_TIMEOUT", "300")),
    "logLevel": "info",
    "logToStdout": "proxy",
    "captureBuffer": 15,
    "startPort": int(os.environ.get("LLAMA_SWAP_START_PORT", "10001")),
    "sendLoadingState": True,
    "includeAliasesInList": False,
    "globalTTL": 0,
    "models": models,
}

overrides = load_yaml(overrides_file)
host_overrides = load_yaml(host_overrides_file)
disabled_models = collect_disabled_models(overrides, host_overrides)
for model_id in disabled_models:
    models.pop(model_id, None)

overrides = dict(overrides)
host_overrides = dict(host_overrides)
overrides.pop("disabled_models", None)
host_overrides.pop("disabled_models", None)
merged = deep_merge(deep_merge(generated, overrides), host_overrides)

def truthy(value: str | None) -> bool:
    if value is None:
        return False
    return value.strip().lower() not in {"", "0", "false", "no", "off"}


def append_flag(cmd: str, flag: str) -> str:
    if flag in cmd:
        return cmd
    return f"{cmd} {flag}".strip()


common_flags = []
if truthy(os.environ.get("LLAMA_SERVER_FLASH_ATTN")):
    common_flags.append("--flash-attn ${env.LLAMA_SERVER_FLASH_ATTN}")
if common_flags:
    for model in merged.get("models", {}).values():
        if not isinstance(model, dict):
            continue
        cmd = model.get("cmd")
        if not isinstance(cmd, str):
            continue
        for flag in common_flags:
            cmd = append_flag(cmd, flag)
        model["cmd"] = cmd

config_file.parent.mkdir(parents=True, exist_ok=True)

header = [
    "# Auto-generated by scripts/rebuild-llama-swap-config.sh",
    "# Edit config/llama-swap.overrides.yaml for shared overrides.",
    f"# Edit {host_overrides_file} for host-local model and resident-set overrides.",
    "",
]

with config_file.open("w", encoding="utf-8") as handle:
    handle.write("\n".join(header))
    yaml.safe_dump(merged, handle, sort_keys=False, allow_unicode=False)

print(f"Generated {config_file} with {len(models)} auto-discovered model(s).")
PY
