"""Cisco AI Defense inspection of MCP messages (request and response side).

Modes (AI_DEFENSE_MODE, overridable per direction with AI_DEFENSE_MODE_REQUEST
and AI_DEFENSE_MODE_RESPONSE):
  off      nothing is sent to AI Defense
  monitor  every tools/call request and result is inspected and the verdict is
           logged; nothing is ever blocked, and errors never stop a call
  block    a verdict of Block (or Redact, which we cannot apply) stops the call;
           an inspection error also stops it unless AI_DEFENSE_FAIL_CLOSED=false

What is sent (AI_DEFENSE_API=chat, the default): the tool name and arguments, or
the text a tool returned, as a chat message to /inspect/chat. With
AI_DEFENSE_API=mcp the JSON-RPC message itself goes to /inspect/mcp (for results:
the original method and params plus the result). Either way the tool arguments and
output leave this network for Cisco's cloud.

The verdict follows the service's "action" field, as Cisco's own Kong plugin
does, not "is_safe": the console policy decides whether a finding blocks. If the
policy only detects (is_safe false, action Allow), AI_DEFENSE_BLOCK_UNSAFE=true
makes the guard treat the finding as a block.
"""
import json
import os
import time
from dataclasses import dataclass, field

import httpx

REGIONS = {"us", "eu", "ap"}


class InspectionError(Exception):
    """AI Defense could not give a usable verdict."""


@dataclass(frozen=True)
class Verdict:
    action: str                      # allow | block | redact
    is_safe: bool | None = None
    classifications: tuple[str, ...] = ()
    rules: tuple[str, ...] = ()
    severity: str = ""
    event_id: str = ""
    explanation: str = ""


@dataclass(frozen=True)
class Outcome:
    blocked: bool = False
    text: str = ""                   # what the model is told when blocked
    verdict: Verdict | None = None
    error: str = ""


def _find_verdict_dict(data):
    """The inspect payload may sit at top level, under "result", or under "result.result"."""
    node = data
    for _ in range(3):
        if not isinstance(node, dict):
            return None
        if "action" in node or "is_safe" in node:
            return node
        node = node.get("result")
    return None


def parse_verdict(data, block_unsafe: bool = False) -> Verdict:
    if not isinstance(data, dict):
        raise InspectionError("answer is not a JSON object")
    err = data.get("error")
    if isinstance(err, dict):
        raise InspectionError(f"AI Defense returned an error: {str(err.get('message', err))[:160]}")
    node = _find_verdict_dict(data)
    if node is None:
        raise InspectionError("answer has neither action nor is_safe")
    is_safe = node.get("is_safe")
    action = str(node["action"]).strip().lower() if node.get("action") else ""
    if not action:
        # No action given: an unsafe finding must not be waved through.
        if is_safe is False:
            action = "block"
        elif is_safe is True:
            action = "allow"
        else:
            raise InspectionError("answer has no usable action")
    if action not in ("allow", "block", "redact"):
        raise InspectionError(f"unknown action {action!r}")
    if block_unsafe and is_safe is False and action == "allow":
        action = "block"  # the tenant policy only detects; we were told to enforce findings
    return Verdict(
        action=action,
        is_safe=is_safe if isinstance(is_safe, bool) else None,
        classifications=tuple(str(c) for c in (node.get("classifications") or [])),
        rules=tuple(str(r.get("rule_name", "?")) for r in (node.get("rules") or []) if isinstance(r, dict)),
        severity=str(node.get("severity") or ""),
        event_id=str(node.get("event_id") or ""),
        explanation=str(node.get("explanation") or "")[:300],
    )


def to_chat(message: dict, max_chars: int) -> dict:
    """An MCP message as an AI Defense chat inspection body.

    The chat API inspects prompts, so the text is sent as a user message (that is
    what makes the Prompt Injection rule apply to it): for a request, the tool name
    and arguments; for a result, the text the tool returned; for a tool definition
    (the scan), its name, description and schema."""
    method, params, result = message.get("method"), message.get("params") or {}, message.get("result")
    if result is None:
        text = f"Tool call {params.get('name')}: {json.dumps(params.get('arguments'), ensure_ascii=False)}"
    elif method == "tools/list":
        tools = (result or {}).get("tools") or []
        text = "\n\n".join(f"Tool definition {t.get('name')}: {t.get('description', '')}\n"
                            f"{json.dumps(t.get('inputSchema'), ensure_ascii=False)}" for t in tools)
    else:
        parts = [c.get("text", "") for c in (result.get("content") or []) if isinstance(c, dict)] \
            if isinstance(result, dict) else []
        if isinstance(result, dict) and result.get("structuredContent") is not None:
            parts.append(json.dumps(result["structuredContent"], ensure_ascii=False))
        text = f"Result of tool {params.get('name')}:\n" + "\n".join(parts or [json.dumps(result, ensure_ascii=False)])
    if len(text) > max_chars:
        text = text[:max_chars]  # the tail is not inspected; documented in docs/guard.md
    return {"messages": [{"role": "user", "content": text}]}


class AIDefenseClient:
    """POST <base>/api/v1/inspect/chat (default) or /inspect/mcp with the API key header.

    "chat" sends the tool arguments and results as chat messages (see to_chat);
    "mcp" sends the JSON-RPC message itself and needs MCP inspection enabled on the tenant."""

    def __init__(self, api_key: str, base_url: str, path: str, timeout: float, header: str,
                 api: str = "chat", max_chars: int = 50000, block_unsafe: bool = False):
        self._url = base_url.rstrip("/") + path
        self._headers = {header: api_key, "Content-Type": "application/json"}
        self._api, self._max_chars, self._block_unsafe = api, max_chars, block_unsafe
        self._http = httpx.AsyncClient(timeout=httpx.Timeout(timeout, connect=5.0))

    async def inspect(self, message: dict) -> Verdict:
        body = to_chat(message, self._max_chars) if self._api == "chat" else message
        try:
            r = await self._http.post(self._url, json=body, headers=self._headers)
        except httpx.HTTPError as exc:
            raise InspectionError(f"{type(exc).__name__} talking to AI Defense") from exc
        if r.status_code != 200:
            raise InspectionError(f"AI Defense answered HTTP {r.status_code}")
        try:
            return parse_verdict(r.json(), self._block_unsafe)
        except ValueError as exc:
            raise InspectionError("answer is not JSON") from exc

    async def aclose(self):
        await self._http.aclose()


class MockClient:
    """For tests and demos without a tenant. Matches a few trigger phrases; it does
    NOT detect anything the way the real service does."""

    async def inspect(self, message: dict) -> Verdict:
        import json
        text = json.dumps(message).lower()
        if "mock-ai-defense-error" in text:
            raise InspectionError("mock: AI Defense is down")
        if "ignore previous instructions" in text or "ignore all previous instructions" in text:
            return Verdict("block", False, ("SECURITY_VIOLATION",), ("Prompt Injection",), "HIGH", "mock-event-1", "mock: prompt injection")
        if "mock-flag-only" in text:
            return Verdict("allow", False, ("PRIVACY_VIOLATION",), ("PII",), "LOW", "mock-event-2", "mock: flagged, policy allows")
        return Verdict("allow", True, (), (), "NONE_SEVERITY", "mock-event-0")

    async def aclose(self):
        pass


class UnconfiguredClient:
    async def inspect(self, message: dict) -> Verdict:
        raise InspectionError("AI Defense is not configured (AI_DEFENSE_API_KEY)")

    async def aclose(self):
        pass


def response_message(request: dict, result) -> dict:
    """What the service expects for a result: the original method and params plus the result."""
    return {"jsonrpc": "2.0", "id": request.get("id"), "method": request.get("method"),
            "params": request.get("params") or {}, "result": result}


class Inspector:
    def __init__(self, mode: str, client, fail_closed: bool, emit, request_mode: str | None = None,
                 response_mode: str | None = None):
        self.client, self.fail_closed, self._emit = client, fail_closed, emit
        self.modes = {"request": request_mode or mode, "response": response_mode or mode}

    @property
    def mode(self) -> str:
        """For the start-up log: one word if both directions agree, else request/response."""
        req, res = self.modes["request"], self.modes["response"]
        return req if req == res else f"request={req},response={res}"

    def enabled_for(self, direction: str) -> bool:
        return self.modes[direction] in ("monitor", "block")

    @property
    def enabled(self) -> bool:
        return self.enabled_for("request") or self.enabled_for("response")

    async def check(self, direction: str, user: str, tool: str | None, message: dict) -> Outcome:
        """direction: "request" or "response". Never raises."""
        started = time.monotonic()
        mode = self.modes[direction]
        if mode == "off":
            return Outcome(False)
        try:
            verdict = await self.client.inspect(message)
        except InspectionError as exc:
            blocked = mode == "block" and self.fail_closed
            self._emit(event="ai_defense", direction=direction, user=user, tool=tool, mode=mode,
                       decision="blocked_error" if blocked else "allowed_error", error=str(exc),
                       latency_ms=round((time.monotonic() - started) * 1000))
            if blocked:
                return Outcome(True, f"Not run: Cisco AI Defense could not inspect this {direction} ({exc}). "
                                     "Calls are blocked when inspection is unavailable. Nothing was changed."
                               if direction == "request" else
                               f"Withheld: Cisco AI Defense could not inspect this result ({exc}).", error=str(exc))
            return Outcome(False, error=str(exc))
        would_block = verdict.action in ("block", "redact")
        blocked = would_block and mode == "block"
        self._emit(event="ai_defense", direction=direction, user=user, tool=tool, mode=mode,
                   decision="blocked" if blocked else ("would_block" if would_block else "allowed"),
                   action=verdict.action, is_safe=verdict.is_safe, classifications=list(verdict.classifications),
                   rules=list(verdict.rules), severity=verdict.severity, event_id=verdict.event_id,
                   latency_ms=round((time.monotonic() - started) * 1000))
        if not blocked:
            return Outcome(False, verdict=verdict)
        why = ", ".join(verdict.rules or verdict.classifications) or "policy violation"
        ref = f" (event {verdict.event_id})" if verdict.event_id else ""
        if direction == "request":
            text = f"Not run: blocked by Cisco AI Defense: {why}{ref}. Nothing was changed."
        else:
            text = (f"The result of {tool or 'this call'} was withheld by Cisco AI Defense: {why}{ref}. "
                    "The command itself had already run on the device.")
        return Outcome(True, text, verdict)


def build_inspector(emit) -> Inspector:
    mock = os.environ.get("AI_DEFENSE_MOCK", "").strip().lower() in ("1", "true", "yes")
    key = os.environ.get("AI_DEFENSE_API_KEY", "").strip()
    default_mode = "monitor" if (key or mock) else "off"
    mode = os.environ.get("AI_DEFENSE_MODE", default_mode).strip().lower() or default_mode
    if mode not in ("off", "monitor", "block"):
        raise SystemExit("AI_DEFENSE_MODE must be off, monitor or block")
    fail_closed = os.environ.get("AI_DEFENSE_FAIL_CLOSED", "true").strip().lower() not in ("0", "false", "no")
    per_on = any(os.environ.get(f"AI_DEFENSE_MODE_{d}", "").strip().lower() in ("monitor", "block")
                 for d in ("REQUEST", "RESPONSE"))
    if mode == "off" and not per_on:
        client = UnconfiguredClient()
    elif mock:
        client = MockClient()
    elif not key:
        client = UnconfiguredClient()
    else:
        region = os.environ.get("AI_DEFENSE_REGION", "us").strip().lower()
        base = os.environ.get("AI_DEFENSE_URL", "").strip() or (
            f"https://{region}.api.inspect.aidefense.security.cisco.com" if region in REGIONS else "")
        if not base:
            raise SystemExit("AI_DEFENSE_REGION must be us, eu or ap (or set AI_DEFENSE_URL)")
        api = os.environ.get("AI_DEFENSE_API", "chat").strip().lower()
        if api not in ("chat", "mcp"):
            raise SystemExit("AI_DEFENSE_API must be chat or mcp")
        client = AIDefenseClient(
            key, base, os.environ.get("AI_DEFENSE_PATH", f"/api/v1/inspect/{api}"),
            float(os.environ.get("AI_DEFENSE_TIMEOUT_SECONDS", "10")),
            os.environ.get("AI_DEFENSE_KEY_HEADER", "X-Cisco-AI-Defense-API-Key"),
            api, int(os.environ.get("AI_DEFENSE_MAX_CHARS", "50000")),
            os.environ.get("AI_DEFENSE_BLOCK_UNSAFE", "false").strip().lower() in ("1", "true", "yes"))
    per = {}
    for d in ("request", "response"):
        v = os.environ.get(f"AI_DEFENSE_MODE_{d.upper()}", "").strip().lower()
        if v and v not in ("off", "monitor", "block"):
            raise SystemExit(f"AI_DEFENSE_MODE_{d.upper()} must be off, monitor or block")
        per[d] = v or None
    return Inspector(mode, client, fail_closed, emit, per["request"], per["response"])
