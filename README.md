# Homelab Agent

Public, sanitized operations snapshot for two NVIDIA DGX GB10 nodes and the LiteLLM control plane, captured on 2026-12-29. The active policy is Decision Router v2.1 (2026-12-31). It routes both agent aliases through Nemotron and prefers Qwen for bounded routine tasks, tool calls and ordinary vision work, with DeepSeek for complex reasoning and large contexts.

## Direct vs. Agent — measured performance

**3.3× faster DeepSeek and 15.0× faster Qwen on simple code edits**, with all trials passing. Nemotron routes each task to an appropriate model profile, giving routine jobs a fast path and reserving stronger reasoning for difficult jobs.

| Task | DeepSeek direct → agent | Qwen direct → agent |
|---|---:|---:|
| General question | 1.020 → **0.261 s** | 0.469 → **0.102 s** |
| Simple code edit | 0.853 → **0.260 s** | 0.914 → **0.061 s** |
| Tool calling | 0.446 → **0.208 s** | 0.037 → 0.037 s |
| Multi-turn tool calling | 0.453 → **0.255 s** | 0.074 → 0.076 s |
| Complex debugging | 0/3 → **3/3 passed** | 0/3 → **3/3 passed** |

Measured on 2026-12-23 with the original Decision Router (three trials per condition). Times are mean elapsed seconds; timed rows achieved 3/3 passes in all conditions. Direct baselines were DeepSeek low and Qwen OpenCode LoRA xhigh; the Qwen direct failure exhausted the reasoning budget. The current v2.1 router has subsequent API, routing and shared-GPU contention verification. [Full benchmark and methodology](docs/DGX_Inventory_Decision.md#5-beforeafter-benchmark-abcd-3회조건).

## Architecture

```mermaid
flowchart LR
  OC[OpenCode / agent clients] --> P[LiteLLM CT112 :4000]
  P --> D[Decision Router v2.1]
  D --> N[gx10 :11434 Nemotron Decision 8B]
  D --> Q[gx10 :11434 Qwen4]
  D --> DS[gx10-2 :8089 DeepSeek V4.1 TensorFold]
  P --> R[(Redis decision state)]
  P --> DB[(PostgreSQL model registry)]
```

| Host | Role |
|---|---|
| gx10 (192.168.0.130) | llama.cpp / llama-swap, Nemotron, Qwen, OpenCode context plugin |
| gx10-2 (192.168.0.131) | TensorFold DeepSeek V4.1, 1M shared context |
| CT112 (192.168.0.112) | LiteLLM, Decision Router callback, Redis |

## Repository contents

- [Decision history and verification](docs/DGX_Inventory_Decision.md), including the initial build report, earlier tuning and the 2026-12-29 diagnosis.
- [Current operations notes](docs/OPERATIONS.md): quick reference for the two DGX nodes, decision thresholds, verification and recovery.
- [gx10](nodes/gx10): serving overrides, wrapper scripts, service and source/build reference.
- [gx10-2](nodes/gx10-2): pinned upstream TensorFold recipe, local patch, launch settings and systemd service.
- [LiteLLM](litellm): active callback, sanitized router config, eight allowlisted model route definitions and example Compose configuration.
- [OpenCode](opencode): Decision context plugin source, DCP thresholds, sanitized example model/agent config.
- [Model manifest](models/manifest.json): pinned artifact source, sizes and checksums. Model files and local caches are stored outside Git.
- [Tests](tests): callback assertions and representative live Nemotron classifications.

The Nemotron Q8_0 file matches the published artifact in [dbirks/NVIDIA-Nemotron-3.5-Decision-8B-GGUF](https://huggingface.co/dbirks/NVIDIA-Nemotron-3.5-Decision-8B-GGUF) at the revision and SHA-256 listed in the manifest. Supply model checkpoints, engine caches, Docker images, PostgreSQL/Redis credentials and SSH/attic keys locally. LAN addresses and site-specific paths are example deployment values.

## Restore order

1. On gx10, check out the pinned llama.cpp commit from source.json, compile with the documented CUDA options, restore the model artifacts to the manifest paths, and merge the checked-in host-local overrides with the node's existing configuration. Keep the llama.cpp root at /home/bear8203/llama.cpp or adjust all paths. Restore any unrelated preloaded model dependencies separately. Use framework-update.sh --config --restart only after validating models and backing up the active configuration. Verify /v1/systemone and the serving routes.
2. On gx10-2, clone the pinned TensorFold recipe, apply tensorfold.patch against the specified commit, place local.sh in scripts/, and use the upstream preparation instructions to reconstruct weights/Engram/assets and local image. Verify spark-attic driver validation and install the included systemd service if appropriate. Check the management-LAN :8089/health endpoint.
3. Configure PostgreSQL and Redis credentials externally. Deploy or merge litellm/config.yaml and decision_router.py into the LiteLLM instance. Use compose.example.yaml as a reference for a fresh deployment; it has not been applied to production. Restore the eight route definitions in routes.json using the LiteLLM model registry API. Supply upstream API credential placeholders locally and adapt endpoints if needed. Existing deployments should be updated selectively rather than recreated. Grant clients access to the desired aliases. Enable shadow mode first, verify routing, then set the Redis decision_router:shadow_mode key to 0 to activate rewriting.
4. Install the local OpenCode plugin into ~/.local/share/opencode-plugins/decision-context, install its pinned dependencies there, and merge opencode.example.json with existing OpenCode configuration. Set LITELLM_API_KEY externally. Merge dcp.jsonc, then reload OpenCode when sessions are idle. Example configuration includes only the Decision-relevant plugins; unrelated MCP and memory settings are site-specific.
5. Run the callback assertion test using a Python environment containing the same dependencies as LiteLLM. The final four test cases call the configured real Nemotron endpoint.

```bash
python tests/test_router.py litellm/decision_router.py
```

The deployment settings and test logs were captured, then sanitized for publication; a clean-room rebuild of the two nodes has not been performed. The inventory records previous verification, operational limits and rollback details.
