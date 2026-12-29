# Local llama.cpp Stack

This tree is the local DGX GB10 single-node runtime for `llama.cpp` plus `llama-swap`.

## Layout

- canonical `ggml-org/llama.cpp` `master` checkout used for server builds
- `models/`: GGUF models discovered by the config generator
- `config/`: runtime env, generated llama-swap config, and manual overrides
- `scripts/`: config rebuild, launcher, and status helpers
- `systemd/`: source user-unit file
- `bin/`: local helper binaries, including `llama-swap`
- `logs/`: timestamped updater logs

## Build Defaults

`llama.cpp-update.sh` configures `llama.cpp` for this host with these defaults:

- `-G Ninja`
- `-DCMAKE_BUILD_TYPE=Release`
- `-DGGML_CUDA=ON`
- `-DGGML_CUDA_GRAPHS=ON`
- `-DGGML_NATIVE=ON`
- `-DCMAKE_CUDA_ARCHITECTURES=${LLAMA_CUDA_ARCH:-121a-real}`

Optional toggles:

- `LLAMA_ENABLE_FA_ALL_QUANTS=1` -> `-DGGML_CUDA_FA_ALL_QUANTS=ON`
- `LLAMA_ENABLE_RPC=1` -> `-DGGML_RPC=ON`
- `LLAMA_ENABLE_CURL=1` -> `-DLLAMA_OPENSSL=ON` and compatibility `-DLLAMA_CURL=ON`

Runtime CUDA tuning:

- `GGML_CUDA_GRAPH_OPT=1` enables the single-GPU CUDA concurrent-streams path that upstream llama.cpp exposes for token-generation optimization. It is separate from `-DGGML_CUDA_GRAPHS=ON` and is safe to keep on this GB10 cluster.
- `CUDA_SCALE_LAUNCH_QUEUES=4x` is documented upstream too, but it is mainly a multi-GPU pipeline-parallelism knob, so it stays off here.
- `--no-mmap` is part of the shared `LLAMA_SERVER_EXTRA_ARGS` baseline so model loads avoid memory-mapped file behavior on every generated server command.

Notes:

- `LLAMA_CUDA_COMPILER` is set automatically only when `/usr/local/cuda/bin/nvcc` should be preferred over another `nvcc` on `PATH`.
- `ccache` is used automatically when installed.
- Current upstream `llama.cpp` uses `GGML_*` options as the primary interface. `LLAMA_CURL` is already in the deprecated path, so this stack treats the curl toggle as a compatibility switch and enables `LLAMA_OPENSSL` with it.
- Current upstream Blackwell handling in the official `ggml-org/llama.cpp` `master` checkout uses the `120a-real` / `121a-real` family for GB10-class hardware; this tree keeps the build arch on that path instead of forcing `100`.
- `LLAMA_SERVER_CTX_SIZE` defaults to `20480` unless you override it. Restart `llama-swap` after changing it so new model loads pick up the updated baseline context.
- `LLAMA_SERVER_BATCH_SIZE` and `LLAMA_SERVER_UBATCH_SIZE` default to `4096`, and `LLAMA_SERVER_CACHE_TYPE_K` / `LLAMA_SERVER_CACHE_TYPE_V` default to `q4_0`, so the fleet starts from the same KV-cache baseline as the current shared profile.
- Host-local runtime defaults can be added via `config/llama.env.<hostname -s>` and are loaded after the shared `config/llama.env` on matching hosts.
- Both nodes use `/home/bear8203/llama.cpp/repo/build/bin/llama-server` as the canonical `llama-server` binary.
- Multimodal models with an `mmproj` inherit `LLAMA_SERVER_IMAGE_MIN_TOKENS=1024` by default, while `LLAMA_SERVER_IMAGE_MAX_TOKENS` stays unset unless a specific route needs a tighter cap. The vision floor stays centralized in [config/llama.env](/home/bear8203/llama.cpp/config/llama.env).

## Runtime Design

- `llama-swap` is the public listener on `0.0.0.0:11434` by default.
- The UI is expected at `http://HOST:11434/ui`.
- The OpenAI-compatible API base is `http://HOST:11434/v1`.
- Upstream `llama-server` processes bind to `127.0.0.1` only and use dynamic ports starting at `10001`.
- Raw `llama-server` is never exposed publicly.

## QSFP On-Demand Control

Use the direct-link interconnect only when needed.

```bash
/home/bear8203/llama.cpp/scripts/qsfp-control.sh status
/home/bear8203/llama.cpp/scripts/qsfp-control.sh down
/home/bear8203/llama.cpp/scripts/qsfp-control.sh up
/home/bear8203/llama.cpp/scripts/qsfp-control.sh --node2 status
/home/bear8203/llama.cpp/scripts/qsfp-control.sh --node2 down
/home/bear8203/llama.cpp/scripts/qsfp-control.sh --node2 up
```

- The hot-plug power-saving toggle is `/etc/nvidia/cx7-hotplug-enabled`.
- Use `192.168.0.131` for day-to-day `gx10-2` SSH, service, and model management; keep the QSFP alias path for direct-link power and link-state checks.

Runtime defaults live in [config/llama.env](/home/bear8203/llama.cpp/config/llama.env). This keeps operational tuning separate from the generated YAML.

The current baseline values are documented in [config/llama-swap-defaults.md](/home/bear8203/llama.cpp/config/llama-swap-defaults.md).

## Model Discovery

The config generator supports:

- Single-file `*.gguf` models directly under `models/`
- Directory-based models under `models/<name>/`
- Directory-based multi-shard GGUF models
- Directory-based multimodal models with `mmproj` GGUF files

Rules:

- Root-level single-file models get IDs based on the file stem.
- Directory-based models get IDs based on the directory name.
- IDs are lowercased and normalized to `a-z0-9-`.
- If a directory has multiple GGUF shards, the first shard is preferred.
- If a directory contains an `mmproj` GGUF, it is added with `--mmproj`.

## Embedding Models

- Dedicated embedding GGUFs must be launched with `--embedding` and the pooling mode required by the checkpoint, so the OpenAI-compatible `POST /v1/embeddings` route is available.
- If an embedding model is loaded as a normal chat server, it can still appear in `/v1/models`, but `/v1/embeddings` will return `501` until the launch line is fixed.
- For agent-driven imports, put the embedding-specific `cmd` override in the host-local override file, regenerate `llama-swap`, restart the service, and then verify with a real embeddings request.

Example:

```bash
/home/bear8203/llama.cpp/repo/build/bin/llama-server --host 127.0.0.1 --port ${PORT} \
  --model /home/bear8203/llama.cpp/models/qwen3-embedding-0-6b-q4-k-m/qwen3-embedding-0.6b-q4_k_m.gguf \
  --embedding --pooling cls --no-webui
```

## Manual Overrides

Persistent manual edits belong in the override files, not in the generated [config/llama-swap.yaml](/home/bear8203/llama.cpp/config/llama-swap.yaml).

- Shared across both nodes: [config/llama-swap.overrides.yaml](/home/bear8203/llama.cpp/config/llama-swap.overrides.yaml)
- Host-local on `gx10`: [config/llama-swap.gx10.overrides.yaml](/home/bear8203/llama.cpp/config/llama-swap.gx10.overrides.yaml)
- Host-local on `gx10-2`: managed only on `gx10-2` itself; do not keep a `gx10-2` override or env copy in the `gx10` tree.
- Do not keep duplicate root-level copies such as `llama-swap.gx10-2.overrides.yaml` or `llama.env.gx10-2`; `config/` is the canonical location for runtime overrides and env files on the node that owns them.

Typical uses:

- Add aliases
- Set per-model `ttl` for full unload, or `sleep-idle-seconds` for low-memory sleep
- Add per-model environment variables
- Override the generated command for a specific model
- Add top-level `disabled_models` in a host override to keep auto-discovered model files on disk while excluding them from the generated runtime config
- Use a per-model `cmd` override for model-specific tuning, such as `qwen3-6-27b-mtp` on `gx10-2` running at `--ctx-size 245760` while the global default stays at `20480`
- Put resident groups and preload hooks in the host-local override file for that node, not in the shared override file
- `gx10-2` now serves `qwen3-6-27b-mtp` as a text-only MTP profile at `--ctx-size 245760 --batch-size 8192 --ubatch-size 4096 --cache-ram 4096 --cache-reuse 0 --cache-idle-slots --cache-prompt --kv-unified --ctx-checkpoints 16 --checkpoint-min-step 256 --slot-prompt-similarity 0.55 --threads 12 --threads-batch 12 --threads-http 4 --parallel 2 --reasoning auto --spec-type draft-mtp --spec-draft-n-max 2 --sleep-idle-seconds -1 --flash-attn on`; the old `qwen3-5-122b-a10b-ud-q4-k-xl` route is excluded through `disabled_models`, and the model stays available on demand instead of being pinned into `resident-local` or `on_startup.preload`
- `gx10` keeps `agents-a1-q4-k-m` configured as the text-only startup-preloaded route on `10001` with the model card's 262K context (`--ctx-size 262144`) and `--mmproj /home/bear8203/llama.cpp/models/agents-a1-q4-k-m/Agents-A1-mmproj.gguf`, keeps `--sleep-idle-seconds -1`, and uses the token-based vision floor `--image-min-tokens ${env.LLAMA_SERVER_IMAGE_MIN_TOKENS}`; `gemma4-26b-mtp` remains the multimodal slot on `10002` with the model-card MTP drafter and paired `mmproj`; `qwen3-6-35b-a3b-mtp` stays on-demand with `--ctx-size 215040`, while `qwen-agentworld-35b-a3b-ud-q4-k-xl` has moved to `gx10-2` as the mirrored text-only AgentWorld route with the same `--ctx-size 262144 --batch-size 8192 --ubatch-size 4096 --cache-type-k q8_0 --cache-type-v q4_0 --cache-ram 8192 --cache-reuse 2048 --kv-unified --cont-batching --cache-idle-slots --cache-prompt --ctx-checkpoints 64 --checkpoint-min-step 2048 --slot-prompt-similarity 0.35 --threads 12 --threads-batch 12 --threads-http 4 --parallel 2 --reasoning auto --jinja --chat-template-file /home/bear8203/llama.cpp/models/qwen-agentworld-35b-a3b-ud-q4-k-xl/chat_template_system_message_order_agentworld.jinja`; `qwen3-6-35b-a3b-uncensored-hauhaucs-aggressive` has moved to `gx10-2` as a resident route with `--sleep-idle-seconds -1`; both gx10 routes now inherit the host-local `q8_0/q4_0` KV policy.
- Reasoning-only hard-switch note for Qwen3.5-family templates: [qwen3.5-thinking-hard-switch.md](/home/bear8203/llama.cpp/qwen3.5-thinking-hard-switch.md). This covers the `enable_thinking` / `/think` / `/no_think` pattern and intentionally excludes tool-calling scaffolding.
- Qwen3.6 GGUF template and tool-call note: [qwen3.6-toolcall-template-note.md](/home/bear8203/llama.cpp/qwen3.6-toolcall-template-note.md). This captures the embedded `tokenizer.chat_template` baseline for `qwen3-6-35b-a3b-ud-q4-k-xl` and the JSON-first tool-call guidance carried into [repo/models/templates/qwen3.6-opencode-v1.jinja](/home/bear8203/llama.cpp/repo/models/templates/qwen3.6-opencode-v1.jinja).
- Gemma 4 E4B OBLITERATED was removed from `gx10`; the model directory and host-local override were deleted so it no longer appears in `llama-swap`.
- `gx10-2` embedding/reranker guardrail: `qwen3-embedding-4b` is pinned to `--ctx-size 32768 --batch-size 8192 --ubatch-size 2048 --parallel 1 --embedding --pooling last` and inherits the shared cache defaults; `qwen-qwen3-reranker-0-6b` is pinned to `--ctx-size 8192 --batch-size 2048 --ubatch-size 2048 --parallel 2 --no-cache-prompt --no-cache-idle-slots --cache-ram 0 --ctx-checkpoints 0 --threads 6 --threads-batch 6 --threads-http 2 --embedding --pooling rank --rerank` so it stays lean and stateless. Leave both blocks unchanged unless the embedding or reranker route itself is being edited.
- `gx10` chat guardrail: `gemma4-26b-mtp` is the live multimodal Gemma route on `10002` with `--ctx-size 262144 --parallel 2 --cache-type-k q4_0 --cache-type-v q4_0 --kv-unified --cache-prompt --cache-reuse 4096 --cache-ram 8192 --ctx-checkpoints 64 --checkpoint-min-step 2048 --slot-prompt-similarity 0.30 --jinja --mmproj /home/bear8203/llama.cpp/models/gemma4-26b-mtp/mmproj-Gemma4-26B-A4B-QAT-Uncensored-HauhauCS-Balanced-BF16.gguf --spec-draft-model /home/bear8203/llama.cpp/models/gemma4-26b-mtp/mtp-gemma-4-26B-A4B-it.gguf --spec-type draft-mtp --spec-draft-n-max 2`; `qwen3-6-35b-a3b-ud-q4-k-xl` is pinned to `--ctx-size 421888 --parallel 4 --kv-unified --cache-prompt --cache-reuse 256 --cache-ram 16384 --ctx-checkpoints 64 --checkpoint-min-step 256 --slot-prompt-similarity 0.3 --reasoning auto` with the built-in default Jinja template. Leave both blocks unchanged unless the chat route itself is being edited.
- Keep gx10 and gx10-2 configuration scope separate. `gx10` overrides live only in `config/llama-swap.gx10.overrides.yaml`; `gx10-2` overrides live only in `config/llama-swap.gx10-2.overrides.yaml`. For any gx10-2 request, connect to `192.168.0.131` directly, inspect that node's files and service state there, and do not treat gx10-local script output as a substitute for node2 verification.
- `gx10` `qwen3.6` uses `--kv-unified` and `--cache-prompt` to keep long prefixes resident and reduce full prompt recomputation. gemma4-26b-mtp is the live multimodal Gemma slot on 10002, so keep its --mmproj explicit and leave the MTP drafter in place when editing that route.
- For Nemotron Cascade on `gx10-2`, the default profile is `--reasoning off`, `--temp 0.35`, `--top-p 0.9`, `--top-k 40`, `--min-p 0.03`, `--repeat-penalty 1.02`, `--repeat-last-n 128`, `--dry-multiplier 0.7`, `--ctx-size 20480`, `--flash-attn on`, `--cache-type-k q8_0`, and `--cache-type-v q8_0`, with the OpenCode-friendly ver0.1 template stored at `models/nemotron-cascade-2-30b-a3b-mxfp4-moe/nemotron-opencode-v0.1.jinja`; the current template also emits a richer tool policy, normalized per-parameter summaries with `required`/`default` metadata, a single generic tool-call/tool-response example, exact-literal guidance for path-like tool arguments, and the `tool_call_id` pairing needed for OpenAI-style `tool_calls`

## Common Operations

Framework refresh:

```bash
/home/bear8203/llama.cpp/framework-update.sh
```

Install missing dependencies:

```bash
/home/bear8203/llama.cpp/framework-update.sh --deps
```

Pull upstream only:

```bash
/home/bear8203/llama.cpp/framework-update.sh --pull
```

Build only:

```bash
LLAMA_CUDA_ARCH=121a-real /home/bear8203/llama.cpp/framework-update.sh --build
```

Enable optional build features:

```bash
LLAMA_ENABLE_FA_ALL_QUANTS=1 LLAMA_ENABLE_RPC=1 /home/bear8203/llama.cpp/framework-update.sh --build
```

One-command model import from Hugging Face:

```bash
/home/bear8203/llama.cpp/model-download.sh ggml-org/gemma-3-1b-it-GGUF
/home/bear8203/llama.cpp/model-download.sh --node2 unsloth/Qwen2.5-VL-7B-Instruct-GGUF
```

If you need a specific quantization or `mmproj` variant for one import, override the per-run preference order:

```bash
/home/bear8203/llama.cpp/model-download.sh \
  --model-preference 'Q3_K_P,Q3_K_M,Q4_K_M,Q5_K_M' \
  --mmproj-preference 'F16,BF16,F32' \
  HauhauCS/Qwen3.5-122B-A10B-Uncensored-HauhauCS-Aggressive
```

Delete a model by Hugging Face repo path or local model dir:

```bash
/home/bear8203/llama.cpp/model-remove.sh ggml-org/gemma-3-1b-it-GGUF
/home/bear8203/llama.cpp/model-remove.sh --model-dir gemma-3-1b-it
/home/bear8203/llama.cpp/model-remove.sh --node2 unsloth/Qwen2.5-VL-7B-Instruct-GGUF
```

The importer chooses one GGUF set using `LLAMA_MODEL_PREFERENCE`, downloads matching `mmproj` and one `.jinja` template when present, stores metadata under `models/<name>/.llama-model.json`, regenerates `config/llama-swap.yaml`, and restarts the service only if it is already enabled or active.
Quantization sidecars such as `*.imatrix.gguf` are not imported for serving; they are only useful when re-quantizing or reproducing a GGUF build.
If a model directory already contains a hand-written `.jinja` file, the config generator will wire it in even when the remote repository did not provide a template.
Resident multi-model behavior is configured per node in `config/llama-swap.<hostname>.overrides.yaml` with top-level `groups` and `hooks`; use a `persistent: true`, `swap: false`, `exclusive: false` group plus `hooks.on_startup.preload` when you want multiple local models loaded together after reboot on that specific host. On `gx10-2`, the resident preload set now includes `qwen-agentworld-35b-a3b-ud-q4-k-xl` plus `qwen-qwen3-reranker-0-6b`, `qwen3-embedding-4b`, `ornith-1-0-35b`, and `qwen3-6-35b-a3b-uncensored-hauhaucs-aggressive`; `qwen3-6-27b-mtp` stays on-demand, and `models-max` is set to `6` so the resident quartet, AgentWorld, and the extra route can coexist. On `gx10`, the resident set now includes `agents-a1-q4-k-m`; `gemma4-26b-mtp` remains the live multimodal slot on `10002` with the model-card MTP drafter, `qwen3-6-35b-a3b-mtp` stays on-demand, and `qwen-agentworld-35b-a3b-ud-q4-k-xl` has moved to `gx10-2`; `agents-a1-q4-k-m` uses the model card's 262K serving profile with `--mmproj /home/bear8203/llama.cpp/models/agents-a1-q4-k-m/Agents-A1-mmproj.gguf`, is startup-preloaded, and stays ready with `--sleep-idle-seconds -1`.
`gx10` now has a live `gemma4-26b-mtp` route on `10002`; keep `--mmproj` explicit and preserve the MTP drafter when editing that slot.
For multimodal models, keep `--mmproj` explicit in the host-local override and use the token-based `--image-min-tokens` / `--image-max-tokens` knobs only when the model needs an explicit vision span override. Text-only MTP routes like `qwen3-6-27b-mtp` omit `--mmproj` and use `--spec-type draft-mtp --spec-draft-n-max 2` instead. `ornith-1-0-35b` is also text-only and now inherits the node2 `q8_0/q4_0` cache defaults at `--ctx-size 262144 --parallel 2 --batch-size 8192 --ubatch-size 4096 --cache-reuse 2048 --cont-batching --ctx-checkpoints 64 --checkpoint-min-step 2048 --slot-prompt-similarity 0.35` with no `mmproj` path. `gemma4-26b-mtp` follows that rule with the paired `mmproj` and MTP drafter.
The remover deletes the matching model directory, regenerates `config/llama-swap.yaml`, and can optionally restart `llama-swap` with `--restart`.
Use `--node2` as the shorthand for the gx10-2 node; keep `--node` only for arbitrary `user@host` targets.
While a download is still in progress, the importer keeps a `.llama-model.downloading` marker in the model directory, and the config generator skips that directory until the import finishes and writes `.llama-model.json`.

Regenerate llama-swap config after changing `models/` by hand:

```bash
/home/bear8203/llama.cpp/framework-update.sh --config
```

Install or refresh the user service file:

```bash
/home/bear8203/llama.cpp/framework-update.sh --service
/home/bear8203/llama.cpp/framework-update.sh --node2 --service
```

`framework-update.sh --service` now also enables user lingering, so the user service can come back after a reboot without an interactive login. If you want to start it immediately after a service refresh, run:

```bash
systemctl --user enable --now llama-swap.service
```

`framework-update.sh` now restarts the user service automatically after `--build`, `--swap`, or `--restart`, so binary updates take effect without a manual follow-up restart.

Restart the running user service:

```bash
/home/bear8203/llama.cpp/framework-update.sh --restart
/home/bear8203/llama.cpp/framework-update.sh --node2 --restart
```

Inspect status:

```bash
/home/bear8203/llama.cpp/framework-update.sh --status
/home/bear8203/llama.cpp/framework-update.sh --node2 --status
```

For day-to-day remote node management from `gx10`, use `framework-update.sh --node2 ...` for framework refresh, service restart, and process/status inspection, and keep `model-download.sh --node2 ...` / `model-remove.sh --node2 ...` for model catalog changes on `gx10-2`. Those wrappers now default to `192.168.0.131` for node2.

Compatibility note:

- `llama.cpp-update.sh` still exists and forwards to `framework-update.sh`.

## User Service Notes

The service is a user unit, not a system unit.

Useful commands:

```bash
systemctl --user daemon-reload
systemctl --user enable --now llama-swap.service
systemctl --user status llama-swap.service
journalctl --user -u llama-swap.service -n 200 --no-pager
```

If you want the user service to survive without an active login session, enable lingering explicitly:

```bash
loginctl enable-linger bear8203
```

This is now applied automatically by `framework-update.sh --service`, but the explicit command is still the recovery fallback.

## gx10 Qwen3.8 27B FastMTP (2026-10-08)

The on-demand `qwen38-27b` alias serves `qwen3.8-27b` with 262144 native context, Q4_K_P weights, BF16 vision and the HauhauCS FastMTP draft. Its host-local override uses `repo-fastmtp/build/bin/llama-server`, a private copy of official serving commit `ed7ac35e1ee4` with the publisher d2t runtime patch. The canonical framework wrapper still manages `repo/`; the dedicated FastMTP binary must be rebuilt separately when that runtime changes. The exact patch and Release/121a-real build log are preserved under `/home/bear8203/backups/qwen38-27b/20261008-install/`.

Large chat routes now swap within `chat-local`; the embedding and reranker remain in persistent `resident-local`. Qwen uses parallel/concurrency 4 and idle TTL -1, and is the startup-default chat model. The stable CyberTiel/Ornith API route is retained on demand with its existing parallel 8 and context, and is excluded from startup preload. Tuning and comparison evidence is documented in `reports/2026-10-08-qwen38-27b-q4-k-p-vs-ornith15.md`.

Latest gx10 policy (2026-10-11): Qwen3.8 is disabled and its files/runtime/parallel-4 override are retained. Cyber-Tiel-Coder is the startup-default using the stable Ornith API ID, with its 262144 context, parallel 8, BF16 vision, and MTP settings. The route explicitly uses `models/ornith-1-5-35b-a3b-abliterated-tiel-calibrated-mtpv2-25g-ice/chat_template.qwen-sharp-v22.5.0.jinja` from `peculiar-ragdoll/Qwen-Sharp-Chat-Templates` revision `6a78b888557f8c9987f51bca98d02d8f69682044`; removing `--chat-template-file` restores the unchanged GGUF-embedded template. Embedding and reranker stay startup-preloaded.

Current gx10 policy (2026-10-27): `nanbeige4-3-33b-uncensored` is the startup-default chat model, serving Nanbeige 4.3 33B Q4_K_M at 262144 total context and parallel 4 with q8_0/q4_0 KV. The old Ornith/CyberTiel API ID is disabled, while its model files and override backup remain for rollback. Embedding and reranker remain startup-preloaded. See `config/llama-swap.gx10.overrides.yaml` for active flags and `AGENT-DGX-INVENTORY.md` for verification.
