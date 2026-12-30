"""
LiteLLM Decision Router callback for DGX Spark dual-model routing.

Intercepts only the two new agent aliases:
  - deepseek-v4-flash-agent  (quality-first)
  - qwen4-35b-a3b-agent      (speed-first)

It asks the local NVIDIA Nemotron 3.5 Decision 8B model (/v1/systemone)
for task classification and then deterministically selects one of the
existing direct-call aliases. Direct aliases are never intercepted, so
there is no recursive routing or double billing.

Shadow mode is controlled by Redis key `decision_router:shadow_mode`
("1" = record decisions only, "0" = rewrite model). If Redis is
unavailable, the env default DECISION_ROUTER_SHADOW is used.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import time
from typing import Any, Dict, List, Optional, Tuple

import httpx
import litellm
from fastapi import HTTPException
from litellm.integrations.custom_logger import CustomLogger

try:
    import redis.asyncio as aioredis
except Exception:  # pragma: no cover - redis is expected in the LiteLLM image
    aioredis = None


AGENT_ALIASES: Dict[str, str] = {
    "deepseek-v4-flash-agent": "deepseek",
    "qwen4-35b-a3b-agent": "qwen",
}

DIRECT_ALIASES = {
    "qwen4-35b-a3b-instruct",
    "qwen4-35b-a3b-opencode",
    "qwen4-35b-a3b-thinking",
    "deepseek-v4-flash",
    "deepseek-v4-flash-high",
    "deepseek-v4-flash-max",
}

ALLOWED_CANDIDATES: Dict[str, List[str]] = {
    "deepseek": [
        "deepseek-v4-flash-high",
        "deepseek-v4-flash",
        "deepseek-v4-flash-max",
        "qwen4-35b-a3b-instruct",
        "qwen4-35b-a3b-opencode",
        "qwen4-35b-a3b-thinking",
    ],
    "qwen": [
        "qwen4-35b-a3b-opencode",
        "qwen4-35b-a3b-instruct",
        "qwen4-35b-a3b-thinking",
        "deepseek-v4-flash-high",
        "deepseek-v4-flash-max",
    ],
}

DEFAULT_TARGET: Dict[str, str] = {
    "deepseek": "deepseek-v4-flash-high",
    "qwen": "qwen4-35b-a3b-opencode",
}

VISION_CAPABLE = {
    "qwen4-35b-a3b-instruct",
    "qwen4-35b-a3b-opencode",
    "qwen4-35b-a3b-thinking",
    "deepseek-v4-flash",
    "deepseek-v4-flash-high",
    "deepseek-v4-flash-max",
}

VIDEO_CAPABLE = {alias for alias in VISION_CAPABLE if alias.startswith("qwen4-")}

THINKING_CAPABLE = {
    "qwen4-35b-a3b-opencode",
    "qwen4-35b-a3b-thinking",
    "deepseek-v4-flash-high",
    "deepseek-v4-flash-max",
}

NEMOTRON_URL = os.environ.get(
    "DECISION_ROUTER_NEMOTRON_URL",
    "http://192.168.0.130:11434/v1/systemone",
)
NEMOTRON_MODEL = os.environ.get(
    "DECISION_ROUTER_NEMOTRON_MODEL",
    "nemotron-decision-8b",
)
NEMOTRON_TIMEOUT = float(os.environ.get("DECISION_ROUTER_TIMEOUT", "5.0"))
SHADOW_DEFAULT = os.environ.get("DECISION_ROUTER_SHADOW", "1")
POLICY_VERSION = 3
REDECISION_CYCLES = 8
STAGE_REDECISION_CYCLES = 4
SWITCH_COOLDOWN = 4
SESSION_TTL = int(os.environ.get("DECISION_ROUTER_SESSION_TTL", "3600"))
DECISION_CACHE_TTL = int(os.environ.get("DECISION_ROUTER_CACHE_TTL", "300"))
CB_FAILURE_LIMIT = int(os.environ.get("DECISION_ROUTER_CB_FAILURE_LIMIT", "3"))
CB_OPEN_SECONDS = int(os.environ.get("DECISION_ROUTER_CB_OPEN_SECONDS", "60"))

SHADOW_LOG_KEY = "decision_router:shadow_log"
LATENCY_LOG_KEY = "decision_router:latency"
SHADOW_MODE_KEY = "decision_router:shadow_mode"

_redis_client = None
_mem_cache: Dict[str, Any] = {}
_mem_cb: Dict[str, Any] = {}


def _get_redis():
    global _redis_client
    if aioredis is None:
        return None
    if _redis_client is None:
        password = os.environ.get("REDIS_PASSWORD", "")
        host = os.environ.get("REDIS_HOST", "redis")
        port = int(os.environ.get("REDIS_PORT", "6379"))
        _redis_client = aioredis.Redis(
            host=host,
            port=port,
            password=password,
            db=0,
            decode_responses=True,
            socket_connect_timeout=1,
            socket_timeout=1,
        )
    return _redis_client


async def _redis_get(key: str) -> Optional[str]:
    r = _get_redis()
    if r is None:
        return _mem_cache.get(key)
    try:
        return await r.get(key)
    except Exception:
        return _mem_cache.get(key)


async def _redis_set(key: str, value: str, ttl: Optional[int] = None) -> None:
    r = _get_redis()
    if r is None:
        _mem_cache[key] = value
        return
    try:
        if ttl:
            await r.set(key, value, ex=ttl)
        else:
            await r.set(key, value)
    except Exception:
        _mem_cache[key] = value


async def _redis_delete(key: str) -> None:
    r = _get_redis()
    if r is None:
        _mem_cache.pop(key, None)
        _mem_cb.pop(key, None)
        return
    try:
        await r.delete(key)
    except Exception:
        _mem_cache.pop(key, None)
        _mem_cb.pop(key, None)


async def _redis_incr(key: str, ttl: Optional[int] = None) -> int:
    r = _get_redis()
    if r is None:
        _mem_cb[key] = int(_mem_cb.get(key, 0)) + 1
        return int(_mem_cb[key])
    try:
        val = await r.incr(key)
        if ttl:
            await r.expire(key, ttl)
        return int(val)
    except Exception:
        _mem_cb[key] = int(_mem_cb.get(key, 0)) + 1
        return int(_mem_cb[key])


async def _is_shadow_mode() -> bool:
    r = _get_redis()
    if r is None:
        return SHADOW_DEFAULT == "1"
    try:
        val = await r.get(SHADOW_MODE_KEY)
        if val is None:
            return SHADOW_DEFAULT == "1"
        return val == "1"
    except Exception:
        return SHADOW_DEFAULT == "1"


async def _cb_is_open(agent_profile: str) -> bool:
    r = _get_redis()
    if r is None:
        return float(_mem_cb.get(f"open:{agent_profile}", 0)) > time.time()
    try:
        val = await r.get(f"decision_router:cb_open:{agent_profile}")
        return val is not None
    except Exception:
        return float(_mem_cb.get(f"open:{agent_profile}", 0)) > time.time()


async def _cb_record_failure(agent_profile: str) -> None:
    r = _get_redis()
    if r is None:
        count = int(_mem_cb.get(f"fail:{agent_profile}", 0)) + 1
        _mem_cb[f"fail:{agent_profile}"] = count
        if count >= CB_FAILURE_LIMIT:
            _mem_cb[f"open:{agent_profile}"] = time.time() + CB_OPEN_SECONDS
        return
    try:
        count = await _redis_incr(
            f"decision_router:cb_fail:{agent_profile}",
            ttl=CB_OPEN_SECONDS,
        )
        if count >= CB_FAILURE_LIMIT:
            await _redis_set(
                f"decision_router:cb_open:{agent_profile}",
                "1",
                ttl=CB_OPEN_SECONDS,
            )
    except Exception:
        count = int(_mem_cb.get(f"fail:{agent_profile}", 0)) + 1
        _mem_cb[f"fail:{agent_profile}"] = count
        if count >= CB_FAILURE_LIMIT:
            _mem_cb[f"open:{agent_profile}"] = time.time() + CB_OPEN_SECONDS


async def _cb_record_success(agent_profile: str) -> None:
    r = _get_redis()
    if r is None:
        _mem_cb.pop(f"fail:{agent_profile}", None)
        _mem_cb.pop(f"open:{agent_profile}", None)
        return
    try:
        await r.delete(f"decision_router:cb_fail:{agent_profile}")
        await r.delete(f"decision_router:cb_open:{agent_profile}")
    except Exception:
        _mem_cb.pop(f"fail:{agent_profile}", None)
        _mem_cb.pop(f"open:{agent_profile}", None)


def _content_to_text(content: Any) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts: List[str] = []
        for item in content:
            if isinstance(item, dict):
                item_type = item.get("type")
                if item_type == "text":
                    parts.append(str(item.get("text", "")))
                elif item_type in ("image_url", "image"):
                    parts.append("[image]")
                elif item_type in ("video_url", "input_video"):
                    parts.append("[video]")
                elif item_type in ("input_audio", "audio"):
                    parts.append("[audio]")
                else:
                    parts.append("[non-text]")
            elif isinstance(item, str):
                parts.append(item)
        return " ".join(parts)
    return str(content) if content is not None else ""


def _sanitize_text(text: str, max_len: int = 3000) -> str:
    if not text:
        return ""
    text = re.sub(
        r"data:[^;\s]+;base64,[A-Za-z0-9+/=\s]+",
        "[data omitted]",
        text,
    )

    def _code_repl(match: re.Match) -> str:
        block = match.group(0)
        if len(block) > 500:
            return "[code block omitted]"
        return block

    text = re.sub(r"```.*?```", _code_repl, text, flags=re.DOTALL)
    if len(text) > max_len:
        text = text[:max_len] + "...[truncated]"
    return text


def _get_last_user_message(messages: List[Dict[str, Any]]) -> str:
    for msg in reversed(messages):
        if msg.get("role") == "user":
            return _content_to_text(msg.get("content"))
    return ""


def _get_last_assistant_message(messages: List[Dict[str, Any]]) -> str:
    for msg in reversed(messages):
        if msg.get("role") == "assistant":
            return _content_to_text(msg.get("content"))
    return ""


def _get_last_tool_message(messages: List[Dict[str, Any]]) -> str:
    for msg in reversed(messages):
        if msg.get("role") == "tool":
            return _content_to_text(msg.get("content"))
    return ""


def _in_tool_flow(messages: List[Dict[str, Any]]) -> bool:
    if not messages:
        return False
    last = messages[-1]
    role = last.get("role")
    if role == "tool":
        return True
    if role == "assistant" and last.get("tool_calls"):
        return True
    return False


def _is_multimodal(messages: List[Dict[str, Any]]) -> bool:
    for msg in messages:
        content = msg.get("content")
        if isinstance(content, list):
            for item in content:
                if isinstance(item, dict) and item.get("type") in (
                    "image_url",
                    "image",
                    "video_url",
                    "input_video",
                    "input_audio",
                    "audio",
                ):
                    return True
    return False


def _normalize_video(messages: List[Dict[str, Any]]) -> bool:
    """Normalize llama.cpp video parts to the format accepted by LiteLLM."""
    found = False
    for msg in messages:
        content = msg.get("content")
        if not isinstance(content, list):
            continue
        for index, part in enumerate(content):
            if not isinstance(part, dict):
                continue
            kind = part.get("type")
            if kind in ("video_url", "input_video"):
                found = True
                if kind == "input_video":
                    payload = part.get(kind, {})
                    if isinstance(payload, dict):
                        url = payload.get("url") or payload.get("data")
                        if isinstance(url, str):
                            if not url.startswith(("data:", "http://", "https://")):
                                url = "data:video/mp4;base64," + url
                            content[index] = {"type": "video_url", "video_url": {"url": url}}
            elif kind == "image_url":
                payload = part.get(kind, {})
                if isinstance(payload, dict) and str(payload.get("url", "")).startswith("data:video/"):
                    found = True
                    content[index] = {"type": "video_url", "video_url": payload}
    return found


def _has_image(messages: List[Dict[str, Any]]) -> bool:
    return any(
        isinstance(item, dict) and item.get("type") in ("image_url", "image")
        for msg in messages
        for item in (msg.get("content") if isinstance(msg.get("content"), list) else [])
    )


def _has_reasoning_content(messages: List[Dict[str, Any]]) -> bool:
    for msg in messages:
        if msg.get("reasoning_content"):
            return True
    return False


def _request_fingerprint(messages: list) -> str:
    return hashlib.sha256(json.dumps(messages, sort_keys=True, ensure_ascii=False).encode()).hexdigest()


def _tool_names(messages: list) -> list:
    assistant = next((msg for msg in reversed(messages) if msg.get("role") == "assistant"), {})
    return sorted({str((call.get("function") or {}).get("name", "")) for call in assistant.get("tool_calls") or []})


def _recent_stage(messages: list) -> tuple[str, str, bool, bool]:
    """Return latest completed tool batch identity, description, failure and fresh image."""
    suffix = []
    for msg in reversed(messages):
        if msg.get("role") not in ("tool", "user"):
            break
        suffix.insert(0, msg)
        if msg.get("role") == "user":
            break
    tool_results = [m for m in suffix if m.get("role") == "tool"]
    latest_assistant = next((m for m in reversed(messages) if m.get("role") == "assistant"), {})
    calls = latest_assistant.get("tool_calls") or []
    call_summary = []
    for call in calls[:8]:
        function = call.get("function") or {}
        call_summary.append(str(function.get("name", "")) + " " + _sanitize_text(str(function.get("arguments", "")), 220))
    failed = False
    for msg in tool_results:
        text = _content_to_text(msg.get("content")).strip()
        try:
            result = json.loads(text)
        except (ValueError, TypeError):
            result = None
        if isinstance(result, dict):
            status = str(result.get("status", "")).lower()
            exit_code = result.get("exit_code", result.get("exitCode"))
            failed |= status in {"error", "failed", "failure"} or (
                isinstance(exit_code, int) and exit_code != 0
            )
        else:
            failed |= bool(re.match(r"^(?:Error:|Traceback \(most recent call last\):|Tool execution failed|Command failed|Exit code [1-9])", text, re.I))
    identity = _request_fingerprint(tool_results) if tool_results else ""
    return identity, "; ".join(call_summary), failed, _has_image(suffix)


EXPLICIT_MODEL_PATTERNS = [
    re.compile(
        r"(?:use|model|with|switch to|route to|choose)\s+(deepseek-v4-flash(?:-high|-max)?|qwen4-35b-a3b-(?:instruct|thinking|opencode))",
        re.IGNORECASE,
    ),
    re.compile(
        r"model\s*[:=]\s*(deepseek-v4-flash(?:-high|-max)?|qwen4-35b-a3b-(?:instruct|thinking|opencode))",
        re.IGNORECASE,
    ),
]


def _extract_explicit_model(
    messages: List[Dict[str, Any]],
    metadata: Dict[str, Any],
) -> Optional[str]:
    for key in ("requested_model", "model_override", "target_model"):
        val = metadata.get(key)
        if isinstance(val, str) and val in DIRECT_ALIASES:
            return val
    latest = _get_last_user_message(messages)
    for pat in EXPLICIT_MODEL_PATTERNS:
        match = pat.search(latest)
        if match:
            alias = match.group(1)
            if alias in DIRECT_ALIASES:
                return alias
    return None


def _session_key(
    agent_alias: str,
    messages: List[Dict[str, Any]],
    metadata: Dict[str, Any],
) -> str:
    sid = (
        metadata.get("session_id")
        or metadata.get("conversation_id")
        or metadata.get("thread_id")
        or metadata.get("sessionId")
        or metadata.get("conversationId")
    )
    if sid:
        return f"{agent_alias}:{sid}"

    system_text = ""
    for msg in messages:
        if msg.get("role") == "system":
            system_text = _content_to_text(msg.get("content"))
            break

    first_user = ""
    for msg in messages:
        if msg.get("role") == "user":
            first_user = _content_to_text(msg.get("content"))
            break

    raw = f"{agent_alias}|{system_text[:2000]}|{first_user[:2000]}"
    digest = hashlib.sha256(raw.encode("utf-8")).hexdigest()[:32]
    return f"{agent_alias}:{digest}"


async def _get_session_state(session_key: str) -> Optional[Dict[str, Any]]:
    raw = await _redis_get(f"decision_router:session:{session_key}")
    if not raw:
        return None
    try:
        return json.loads(raw)
    except Exception:
        return None


async def _set_session_state(session_key: str, state: Dict[str, Any]) -> None:
    await _redis_set(
        f"decision_router:session:{session_key}",
        json.dumps(state),
        SESSION_TTL,
    )


async def _get_cached_decision(cache_key: str) -> Optional[Dict[str, Any]]:
    raw = await _redis_get(f"decision_router:decision:{cache_key}")
    if not raw:
        return None
    try:
        return json.loads(raw)
    except Exception:
        return None


async def _set_cached_decision(cache_key: str, decision: Dict[str, Any]) -> None:
    await _redis_set(
        f"decision_router:decision:{cache_key}",
        json.dumps(decision),
        DECISION_CACHE_TTL,
    )


async def _record_shadow(record: Dict[str, Any]) -> None:
    r = _get_redis()
    if r is None:
        log = _mem_cache.setdefault(SHADOW_LOG_KEY, [])
        log.append(json.dumps(record))
        _mem_cache[SHADOW_LOG_KEY] = log[-1000:]
        return
    try:
        await r.lpush(SHADOW_LOG_KEY, json.dumps(record))
        await r.ltrim(SHADOW_LOG_KEY, 0, 999)
    except Exception:
        pass


async def _record_latency(latency_ms: float) -> None:
    r = _get_redis()
    if r is None:
        log = _mem_cache.setdefault(LATENCY_LOG_KEY, [])
        log.append(latency_ms)
        _mem_cache[LATENCY_LOG_KEY] = log[-1000:]
        return
    try:
        await r.lpush(LATENCY_LOG_KEY, str(latency_ms))
        await r.ltrim(LATENCY_LOG_KEY, 0, 999)
    except Exception:
        pass


def _build_questions(agent_profile: str) -> Dict[str, Any]:
    candidates = ALLOWED_CANDIDATES[agent_profile]
    candidate_descriptions = {
        "deepseek-v4-flash-high": "Quality-first default DeepSeek high reasoning profile.",
        "deepseek-v4-flash": "DeepSeek instruct profile for simple execution, formatting, or repetitive edits.",
        "deepseek-v4-flash-max": "DeepSeek max reasoning profile for high-difficulty design or complex debugging.",
        "qwen4-35b-a3b-instruct": "Qwen4 instruct profile for clear independent low-difficulty general tasks.",
        "qwen4-35b-a3b-opencode": "Qwen4 OpenCode profile for code editing and tool-centric delegation.",
        "qwen4-35b-a3b-thinking": "Qwen4 thinking profile for medium reasoning tasks.",
    }
    criteria = {c: candidate_descriptions.get(c, c) for c in candidates}
    return {
        "task_type": {
            "type": "choice",
            "instructions": "Classify the current next actionable stage using recent tool calls and their results. Consider the overall user goal but assess only the next stage.",
            "criteria": {
                "image_recognition": "Read an image, OCR, identify objects, inspect screenshots or compare visual evidence against an explicit checklist.",
                "general_qa": "General question or explanation with no code change.",
                "simple_code_edit": "Small, localized code edit or formatting change.",
                "multi_file_feature": "Implement a feature spanning multiple files or modules.",
                "complex_debugging": "Diagnose and fix a complex bug or failure.",
                "tool_calling": "Task centered on calling tools, MCP servers, or skills.",
                "planning": "Design, architecture, or planning task.",
                "format_conversion": "Convert, format, or transform data/text.",
                "repetitive_edit": "Repetitive or mechanical edits.",
                "other": "Other task.",
            },
        },
        "reasoning_needed": {
            "type": "noul",
            "instructions": "Does completing this task require deliberate multi-step reasoning?",
        },
        "difficulty": {
            "type": "score",
            "instructions": "How difficult is the current actionable stage? Routine reading, OCR, local edits, and executing known tests are low difficulty even within complex projects.",
            "criteria": ["trivial", "low", "medium", "high", "very_high"],
        },
        "model_profile": {
            "type": "choice",
            "instructions": "Which model/profile is most suitable for this task?",
            "criteria": criteria,
        },
    }


async def _call_nemotron(state: str, questions: Dict[str, Any]) -> Dict[str, Any]:
    payload = {
        "model": NEMOTRON_MODEL,
        "state": state,
        "questions": questions,
    }
    headers = {"Content-Type": "application/json"}
    async with httpx.AsyncClient(
        timeout=httpx.Timeout(NEMOTRON_TIMEOUT, connect=1.0)
    ) as client:
        response = await client.post(NEMOTRON_URL, json=payload, headers=headers)
        response.raise_for_status()
        return response.json()


def _parse_nemotron_response(response: Dict[str, Any]) -> Dict[str, Any]:
    answers = response.get("answers", {})
    task_type_answer = answers.get("task_type", {})
    reasoning_answer = answers.get("reasoning_needed", {})
    difficulty_answer = answers.get("difficulty", {})
    model_answer = answers.get("model_profile", {})
    required = {"task_type", "reasoning_needed", "difficulty", "model_profile"}
    if not required.issubset(answers):
        raise ValueError("Incomplete Nemotron decision response")

    return {
        "task_type": task_type_answer.get("choice", "other"),
        "task_type_confidence": float(task_type_answer.get("confidence", 0.0)),
        "reasoning_needed": float(reasoning_answer.get("noul", 0.0)) >= 0.5,
        "difficulty": float(difficulty_answer.get("score", 2.0)),
        "difficulty_confidence": float(difficulty_answer.get("confidence", 0.0)),
        "model_profile": model_answer.get("choice"),
        "model_profile_confidence": float(model_answer.get("confidence", 0.0)),
        "needs_tools": task_type_answer.get("choice") == "tool_calling",
        "repeated_failure": False,
    }


def _select_target(
    agent_profile: str,
    nemotron: Dict[str, Any],
) -> Tuple[str, str]:
    task = nemotron["task_type"]
    difficulty = nemotron["difficulty"]
    reasoning = nemotron["reasoning_needed"]
    repeated = nemotron["repeated_failure"]
    confidence = nemotron["task_type_confidence"]
    coding = task in ("simple_code_edit", "multi_file_feature", "tool_calling")
    basic = task in ("general_qa", "other", "format_conversion", "repetitive_edit")
    if difficulty >= 3.5 or (task == "complex_debugging" and not repeated):
        return "deepseek-v4-flash-max", "hard_stage"
    if repeated or task in ("planning", "complex_debugging"):
        return "deepseek-v4-flash-high", "complex_stage"
    if task == "image_recognition" and difficulty <= 2.5:
        if reasoning and difficulty >= 2.0:
            return "qwen4-35b-a3b-thinking", "visual_reasoning"
        return "qwen4-35b-a3b-instruct", "visual_recognition"
    if coding and (difficulty <= 2.5 or (difficulty < 3.0 and confidence >= 0.7)):
        return "qwen4-35b-a3b-opencode", "coding_stage"
    if basic and difficulty <= 1.5 and not reasoning:
        return "qwen4-35b-a3b-instruct", "routine_stage"
    if reasoning and difficulty <= 2.5:
        return "qwen4-35b-a3b-thinking", "medium_reasoning"
    if difficulty >= 3.0:
        return "deepseek-v4-flash-high", "high_difficulty"
    model = nemotron["model_profile"]
    if model in ALLOWED_CANDIDATES[agent_profile] and nemotron["model_profile_confidence"] >= 0.6:
        return model, "nemotron"
    return DEFAULT_TARGET[agent_profile], "default_fallback"


def _build_state(
    agent_profile: str,
    latest_user: str,
    last_assistant: str,
    last_tool: str,
    session_state: Optional[Dict[str, Any]],
    failure_count: int,
    in_tool_flow: bool,
    multimodal: bool,
    has_reasoning: bool,
    explicit_reasoning: str,
) -> str:
    profile_desc = "quality-first" if agent_profile == "deepseek" else "speed-first"
    parts = [
        f"Agent profile: {agent_profile} ({profile_desc})",
        f"Latest user request: {_sanitize_text(latest_user, 3000)}",
        f"Last assistant message: {_sanitize_text(last_assistant, 1000)}",
        f"Last tool result: {_sanitize_text(last_tool, 1000)}",
        f"Session target: {session_state.get('target') if session_state else 'none'}",
        f"Failure count: {failure_count}",
        f"In tool flow: {in_tool_flow}",
        f"Multimodal: {multimodal}",
        f"Has reasoning content: {has_reasoning}",
        f"Explicit reasoning settings: {explicit_reasoning}",
    ]
    return "\n".join(parts)


QWEN_INPUT_LIMIT = 229376
QWEN_OUTPUT_LIMIT = 32768
QWEN_SWITCH_LIMIT = 180000
DEEPSEEK_INPUT_LIMIT = 917504
DEEPSEEK_OUTPUT_LIMIT = 131072
DEEPSEEK_TOKENIZER_URL = os.environ.get(
    "DECISION_ROUTER_DEEPSEEK_TOKENIZER_URL", "http://192.168.0.131:8089/v1/tokenize"
)

QWEN_TOKENIZER_URL = os.environ.get(
    "DECISION_ROUTER_QWEN_TOKENIZER_URL",
    "http://192.168.0.130:11434/upstream/qwen4-35b-a3b-uncensored",
)


def _token_payload(data: dict) -> tuple[dict, int]:
    messages = []
    image_count = 0
    for message in data.get("messages") or []:
        message = dict(message)
        if isinstance(message.get("content"), list):
            content = message["content"]
            image_count += sum(isinstance(part, dict) and part.get("type") in ("image_url", "image") for part in content)
            message["content"] = [
                part for part in content
                if isinstance(part, dict) and part.get("type") in ("text", "input_text")
            ] or ""
        messages.append(message)
    return {"messages": messages, "tools": data.get("tools") or []}, image_count


async def _qwen_input_tokens(data: dict) -> Optional[int]:
    payload, image_count = _token_payload(data)
    # Conservative visual headroom; the upstream still validates actual image/video token counts.
    reserve = image_count * 8192
    if len(json.dumps(payload, ensure_ascii=False).encode("utf-8")) + reserve < 120000:
        return None
    async with httpx.AsyncClient(timeout=httpx.Timeout(12.0, connect=2.0)) as client:
        rendered = await client.post(QWEN_TOKENIZER_URL + "/apply-template", json=payload)
        rendered.raise_for_status()
        tokens = await client.post(
            QWEN_TOKENIZER_URL + "/tokenize",
            json={"content": rendered.json()["prompt"], "add_special": True},
        )
        tokens.raise_for_status()
        return len(tokens.json()["tokens"]) + reserve


async def _deepseek_input_tokens(data: dict) -> Optional[int]:
    payload, image_count = _token_payload(data)
    reserve = image_count * 8192
    if len(json.dumps(payload, ensure_ascii=False).encode("utf-8")) + reserve < 700000:
        return None
    async with httpx.AsyncClient(timeout=httpx.Timeout(12.0, connect=2.0)) as client:
        response = await client.post(DEEPSEEK_TOKENIZER_URL, json=payload)
        response.raise_for_status()
        return int(response.json()["count"]) + reserve


async def _context_target(data: dict, target: str, has_video: bool, switching: bool = False):
    if target.startswith("qwen4-"):
        try:
            input_tokens = await _qwen_input_tokens(data)
        except (httpx.HTTPError, ValueError, KeyError):
            if has_video:
                raise HTTPException(status_code=400, detail="Unable to validate Qwen video context; compact the conversation.")
            target = "deepseek-v4-flash-high"
            input_tokens = None
        limit = QWEN_SWITCH_LIMIT if switching and not has_video else QWEN_INPUT_LIMIT
        if target.startswith("qwen4-") and input_tokens is not None and input_tokens > limit:
            if has_video:
                raise HTTPException(status_code=400, detail="Qwen context length exceeded for video input; compact the conversation.")
            target = "deepseek-v4-flash-high"
        if target.startswith("qwen4-"):
            return target, input_tokens
    try:
        input_tokens = await _deepseek_input_tokens(data)
    except (httpx.HTTPError, ValueError, KeyError):
        # The provider remains authoritative if its tokenizer cannot be reached.
        input_tokens = None
    if input_tokens is not None and input_tokens > DEEPSEEK_INPUT_LIMIT:
        raise HTTPException(status_code=400, detail="DeepSeek context length exceeded; compact the conversation.")
    return target, input_tokens


def _cap_output(data: dict, target: str) -> None:
    limit = QWEN_OUTPUT_LIMIT if target.startswith("qwen4-") else DEEPSEEK_OUTPUT_LIMIT
    values = [data[key] for key in ("max_tokens", "max_completion_tokens") if isinstance(data.get(key), int)]
    if values:
        value = min(limit, *values)
        # Keep both spellings coherent if both are present; LiteLLM deployment defaults use max_tokens.
        data["max_tokens"] = value
        if "max_completion_tokens" in data:
            data["max_completion_tokens"] = value


class DecisionRouterCallback(CustomLogger):
    async def _record_outcome(self, data, status, exception=None):
        metadata = data.get("metadata") or {}
        record = metadata.get("decision_router") or {}
        request_id = record.get("request_id")
        if not request_id or record.get("shadow"):
            return
        error_type = type(exception).__name__ if exception else None
        message = str(exception).lower() if exception else ""
        context_error = bool(exception and (
            "contextwindow" in error_type.lower()
            or "context length" in message or "context_length" in message
            or "context window" in message
        ))
        await _redis_set("decision_router:outcome:" + request_id, json.dumps({
            "status": status, "error_type": error_type, "context_error": context_error
        }), SESSION_TTL)

    async def async_post_call_success_hook(self, data, user_api_key_dict, response):
        await self._record_outcome(data, "success")
        return response

    async def async_post_call_failure_hook(self, request_data, original_exception, user_api_key_dict, traceback_str=None):
        await self._record_outcome(request_data, "failure", original_exception)

    async def async_pre_call_hook(
        self,
        user_api_key_dict,
        cache,
        data: dict,
        call_type: str,
    ):
        try:
            if call_type not in ("acompletion", "completion"):
                return data

            model = data.get("model")
            if model not in AGENT_ALIASES:
                return data

            agent_profile = AGENT_ALIASES[model]
            messages = data.get("messages") or []
            if not messages:
                return data

            metadata = data.get("metadata")
            if not isinstance(metadata, dict):
                metadata = {}

            has_video = _normalize_video(messages)
            explicit_model = _extract_explicit_model(messages, metadata)
            session_key = _session_key(model, messages, metadata)
            session_state = await _get_session_state(session_key)
            if session_state and session_state.get("policy_version") != POLICY_VERSION:
                session_state = None
            previous = session_state or {}
            request_hash = _request_fingerprint(messages)
            new_request = request_hash != previous.get("request_hash")
            tool_identity, recent_calls, tool_failed, fresh_image = _recent_stage(messages)
            previous_outcome = await _redis_get("decision_router:outcome:" + previous["request_id"]) if previous.get("request_id") else None
            outcome = json.loads(previous_outcome) if previous_outcome else {}
            provider_failures = previous.get("provider_failures", 0)
            if outcome.get("status") == "success":
                provider_failures = 0
            elif outcome.get("status") == "failure":
                provider_failures += 1
            elif new_request:
                # A new message after a streamed turn is evidence of progress.
                provider_failures = 0
            tool_failures = 0 if not tool_identity else previous.get("tool_failures", 0)
            if tool_identity and tool_identity != previous.get("tool_identity"):
                tool_failures = tool_failures + 1 if tool_failed else 0
            failure_count = max(tool_failures, provider_failures)
            cycles = previous.get("cycles", 0) + int(new_request)
            since_switch = previous.get("since_switch", SWITCH_COOLDOWN) + int(new_request)
            compacted = bool(previous and len(messages) < previous.get("message_count", 0) - 2)
            request_id = hashlib.sha256(f"{session_key}|{time.time_ns()}".encode()).hexdigest()


            latest_user = _get_last_user_message(messages)
            latest_user_hash = hashlib.sha256(latest_user.encode("utf-8")).hexdigest()
            last_assistant = _get_last_assistant_message(messages)
            last_tool = _get_last_tool_message(messages)
            in_tool_flow = _in_tool_flow(messages)
            multimodal = _is_multimodal(messages)
            has_image = _has_image(messages)
            has_reasoning = _has_reasoning_content(messages)
            explicit_reasoning_keys = [
                k
                for k in (
                    "reasoning_effort",
                    "thinking_budget_tokens",
                    "thinking_budget",
                    "chat_template_kwargs",
                    "reasoning_format",
                )
                if k in data
            ]
            explicit_reasoning = ",".join(explicit_reasoning_keys) if explicit_reasoning_keys else "none"

            new_user = latest_user_hash != previous.get("last_user_hash")
            fresh_image = fresh_image and new_request
            if explicit_model:
                trigger = "explicit_model"
            elif not session_state:
                trigger = "initial"
            elif in_tool_flow and not tool_identity:
                trigger = "tool_flow_keep"
            elif outcome.get("context_error"):
                if not new_request and previous.get("target", "").startswith("deepseek-"):
                    raise HTTPException(status_code=400, detail="DeepSeek context length exceeded; compact the conversation.")
                trigger = "context_recovery"
            elif failure_count >= 2 and (new_request or outcome.get("status") == "failure"):
                trigger = "repeated_failure"
            elif fresh_image:
                trigger = "new_image"
            elif compacted:
                trigger = "compaction"
            elif new_user:
                trigger = "goal_change"
            elif (
                cycles >= STAGE_REDECISION_CYCLES and since_switch >= SWITCH_COOLDOWN
                and tool_identity and new_request and recent_calls
                and previous.get("tool_names") and _tool_names(messages) != previous["tool_names"]
                and not recent_calls.startswith("compress ")
            ):
                trigger = "tool_stage_change"
            elif cycles >= REDECISION_CYCLES and since_switch >= SWITCH_COOLDOWN:
                trigger = "periodic_stage"
            elif in_tool_flow:
                trigger = "tool_flow_keep"
            else:
                trigger = "continuation_keep"

            nemotron_result: Optional[Dict[str, Any]] = None
            decision_latency_ms = 0.0
            decision_error_type = None
            decision_http_status = None
            decision_question_count = 0

            if (
                trigger in ("tool_flow_keep", "repeat_request_keep", "continuation_keep")
                and session_state
                and session_state.get("target") in DIRECT_ALIASES
            ):
                target = session_state["target"]
                decision_source = "session_keep"
                reason = trigger
                nemotron_result = session_state.get("last_nemotron")
            else:
                if explicit_model:
                    target = explicit_model
                    decision_source = "explicit_model"
                    reason = "explicit_model"
                elif trigger in ("context_recovery", "repeated_failure"):
                    target = previous.get("target") if previous.get("target") == "deepseek-v4-flash-max" else "deepseek-v4-flash-high"
                    decision_source = "recovery_policy"
                    reason = trigger
                else:
                    state = _build_state(
                        agent_profile,
                        latest_user,
                        last_assistant,
                        last_tool,
                        session_state,
                        failure_count,
                        in_tool_flow,
                        multimodal,
                        has_reasoning,
                        explicit_reasoning,
                    )
                    state += (
                        f"\nRecent completed tool calls: {recent_calls or 'none'}"
                        f"\nFresh image in latest user/tool batch: {fresh_image}"
                        f"\nCurrent stage trigger: {trigger}"
                        f"\nActual consecutive failure count: {failure_count}"
                    )
                    questions = _build_questions(agent_profile)
                    decision_question_count = len(questions)
                    cache_key = hashlib.sha256(
                        (
                            agent_profile
                            + "|"
                            + state
                            + "|"
                            + json.dumps(questions, sort_keys=True)
                        ).encode("utf-8")
                    ).hexdigest()
                    cached = await _get_cached_decision(cache_key)
                    if cached:
                        nemotron_result = cached
                        decision_source = "cache"
                        reason = "decision_cache"
                    else:
                        if await _cb_is_open(agent_profile):
                            nemotron_result = None
                            decision_source = "circuit_breaker_fallback"
                            reason = "circuit_breaker_open"
                        else:
                            start = time.time()
                            try:
                                response = await _call_nemotron(state, questions)
                                decision_latency_ms = (time.time() - start) * 1000.0
                                nemotron_result = _parse_nemotron_response(response)
                                await _set_cached_decision(cache_key, nemotron_result)
                                await _cb_record_success(agent_profile)
                                decision_source = "nemotron"
                            except Exception as exc:
                                decision_latency_ms = (time.time() - start) * 1000.0
                                decision_error_type = type(exc).__name__
                                if isinstance(exc, httpx.HTTPStatusError):
                                    decision_http_status = exc.response.status_code
                                await _cb_record_failure(agent_profile)
                                nemotron_result = None
                                decision_source = "nemotron_failure_fallback"

                    if nemotron_result is None:
                        if fresh_image and failure_count < 2:
                            target = "qwen4-35b-a3b-opencode" if has_reasoning or tool_identity else "qwen4-35b-a3b-instruct"
                            reason = "nemotron_failure_visual"
                        elif previous.get("target") in DIRECT_ALIASES:
                            target = previous["target"]
                            reason = "nemotron_failure_keep"
                        else:
                            target = DEFAULT_TARGET[agent_profile]
                            reason = "nemotron_failure_default"
                    else:
                        # Derive execution signals from actual request state rather than extra model questions.
                        nemotron_result = dict(
                            nemotron_result,
                            needs_tools=bool(tool_identity) or nemotron_result["task_type"] == "tool_calling",
                            repeated_failure=failure_count >= 2,
                        )
                        target, reason = _select_target(
                            agent_profile,
                            nemotron_result,
                        )
                        if (fresh_image and nemotron_result["difficulty"] <= 2.5
                            and failure_count < 2 and not nemotron_result["repeated_failure"]
                            and nemotron_result["task_type"] not in ("planning", "complex_debugging")
                            and reason != "visual_reasoning"):
                            target = "qwen4-35b-a3b-opencode" if nemotron_result["needs_tools"] or has_reasoning else "qwen4-35b-a3b-instruct"
                            reason = "fresh_image_preference"
                        if target not in DIRECT_ALIASES:
                            target = DEFAULT_TARGET[agent_profile]
                            reason = "invalid_target_fallback"

            if not explicit_model and has_reasoning and target not in THINKING_CAPABLE:
                target = "qwen4-35b-a3b-opencode" if target.startswith("qwen4-") else "deepseek-v4-flash-high"
                reason = "reasoning_content_compatibility"
            if not explicit_model and trigger in ("context_recovery", "repeated_failure"):
                target = "deepseek-v4-flash-high" if target != "deepseek-v4-flash-max" else target
                reason = trigger
            # Apply image compatibility after every selection path and reasoning adjustment.
            if has_image and target not in VISION_CAPABLE:
                target = "qwen4-35b-a3b-opencode"
                reason = "image_vision_fallback"

            if has_video and target not in VIDEO_CAPABLE:
                target = "qwen4-35b-a3b-opencode"
                reason = "video_capability_fallback"

            selected_target = target
            switching = bool(not explicit_model and previous.get("target", "").startswith("deepseek-"))
            target, context_input_tokens = await _context_target(data, target, has_video, switching)

            if target != selected_target:
                reason = "context_window_fallback"
                decision_source = "context_guard"

            shadow = await _is_shadow_mode()
            decision_record = {
                "request_id": request_id,
                "policy_version": POLICY_VERSION,
                "agent_alias": model,
                "agent_profile": agent_profile,
                "session_key": session_key,
                "target": target,
                "reason": reason,
                "source": decision_source,
                "context_input_tokens": context_input_tokens,
                "candidate_target": selected_target,
                "previous_outcome": outcome.get("status"),
                "previous_error_type": outcome.get("error_type"),
                "latency_ms": round(decision_latency_ms, 2),
                "decision_question_count": decision_question_count,
                "decision_error_type": decision_error_type,
                "decision_http_status": decision_http_status,
                "shadow": shadow,
                "trigger": trigger,
                "failure_count": failure_count,
                "fresh_image": fresh_image,
                "cycles_since_decision": cycles,
                "in_tool_flow": in_tool_flow,
                "multimodal": multimodal,
                "has_image": has_image,
                "has_video": has_video,
                "has_reasoning_content": has_reasoning,
                "latest_user_hash": latest_user_hash,
                "timestamp": time.time(),
            }

            await _record_shadow(decision_record)
            if decision_latency_ms > 0:
                await _record_latency(decision_latency_ms)

            new_state = {
                "policy_version": POLICY_VERSION,
                "request_id": request_id,
                "request_hash": request_hash,
                "message_count": len(messages),
                "cycles": cycles if decision_source == "session_keep" else 0,
                "since_switch": since_switch if previous.get("target") == target else 0,
                "tool_identity": tool_identity or previous.get("tool_identity", ""),
                "tool_names": _tool_names(messages) if tool_identity else [],
                "tool_failures": tool_failures,
                "provider_failures": provider_failures,
                "target": target,
                "last_user_hash": latest_user_hash,
                "failure_count": failure_count,
                "updated_at": time.time(),
                "last_decision": decision_record,
                "last_nemotron": nemotron_result,
            }
            await _set_session_state(session_key, new_state)

            metadata["decision_router"] = decision_record
            data["metadata"] = metadata

            if shadow:
                return data

            _cap_output(data, target)
            data["model"] = target
            return data
        except HTTPException:
            raise
        except Exception as exc:
            model = data.get("model")
            if model in AGENT_ALIASES:
                agent_profile = AGENT_ALIASES[model]
                has_video = _normalize_video(data.get("messages") or [])
                fallback = "qwen4-35b-a3b-opencode" if has_video else DEFAULT_TARGET[agent_profile]
                try:
                    fallback, _ = await _context_target(data, fallback, has_video)
                except HTTPException:
                    raise
                except Exception:
                    if not has_video:
                        fallback = "deepseek-v4-flash-high"
                    else:
                        raise HTTPException(status_code=400, detail="Unable to validate Qwen video context.")
                _cap_output(data, fallback)
                data["model"] = fallback
                metadata = data.get("metadata")
                if not isinstance(metadata, dict):
                    metadata = {}
                metadata["decision_router"] = {
                    "agent_alias": model,
                    "target": data["model"],
                    "reason": "exception_fallback",
                    "error": str(exc)[:200],
                }
                data["metadata"] = metadata
            return data


proxy_handler_instance = DecisionRouterCallback()
