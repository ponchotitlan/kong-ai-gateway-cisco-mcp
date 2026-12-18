"""cisco-guard: the hop between Kong and the pyATS MCP server.

Kong authenticates the user (Keycloak + Duo proof) and applies the tool rules.
This service is where Cisco-specific checks run before a call reaches pyATS.
It does four things:

  1. Adds the shared bearer token pyATS requires (Kong doesn't send one, and
     strips the user's own token), so the token lives only here and in pyATS.
  2. For the tools listed in policy.yaml, asks the logged-in user to approve
     the call with a Duo push BEFORE forwarding it. Only an approval lets the
     call through; deny, timeout, Duo down or not configured all refuse it,
     and the model is told nothing ran.
  3. Removes secret values (passwords, keys, SNMP communities...) from tool
     results before the model sees them (redactor.py, GUARD_REDACT).
  4. Writes JSON log lines: one per MCP request (who, method, tool, status,
     time) and one per approval decision. Never arguments, results or tokens.

Everything else passes through unchanged, including streamed (SSE) replies.
AI Defense inspection goes next to the Duo check, at the marked spot.

Trust: this service has no published port. Only containers on the compose
network can reach it, and it refuses requests without the identity header
Kong sets (X-Authenticated-User). That header alone is not a secret: the
network boundary is what keeps anyone but Kong out.
"""
import json
import logging
import os
import re
import sys
import time
from contextlib import asynccontextmanager

import httpx
import approver as approver_mod
import inspector as inspector_mod
import policy as policy_mod
import redactor as redactor_mod
from starlette.applications import Starlette
from starlette.background import BackgroundTask
from starlette.requests import Request
from starlette.responses import JSONResponse, PlainTextResponse, Response, StreamingResponse
from starlette.routing import Route


def _required(name: str) -> str:
    value = os.environ.get(name, "").strip()
    if not value:
        sys.exit(f"{name} is required")
    return value


UPSTREAM_URL = _required("UPSTREAM_URL")
UPSTREAM_TOKEN = _required("PYATS_MCP_HTTP_TOKEN")
if not re.fullmatch(r"[A-Za-z0-9._~+/-]+=*", UPSTREAM_TOKEN):
    sys.exit("PYATS_MCP_HTTP_TOKEN must be a valid bearer token without whitespace")
MAX_BODY_BYTES = int(os.environ.get("MAX_BODY_BYTES", 8 * 1024 * 1024))
UPSTREAM_TIMEOUT = float(os.environ.get("UPSTREAM_TIMEOUT_SECONDS", 120))
POLICY = policy_mod.load(os.environ.get("POLICY_FILE", "/srv/policy.yaml"))
APPROVER = approver_mod.build_approver()

# Not forwarded to pyATS: hop-by-hop headers, the caller's own credentials, and
# the identity headers Kong adds (pyATS has no use for them).
_DROP_REQUEST_HEADERS = {
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te",
    "trailers", "transfer-encoding", "upgrade", "host", "content-length", "authorization",
}
_DROP_RESPONSE_HEADERS = {
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te",
    "trailers", "transfer-encoding", "upgrade", "content-length",
    # uvicorn adds its own; forwarding pyATS's would duplicate them.
    "date", "server",
}

log = logging.getLogger("cisco-guard")
logging.basicConfig(level=logging.INFO, stream=sys.stdout, format="%(message)s")


def emit(**event) -> None:
    """One JSON line per event, for Vector -> Splunk."""
    log.info(json.dumps({"ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "source": "cisco-guard", **event}))


# Remove secret values (passwords, keys, communities...) from tool results. On by default.
REDACT = os.environ.get("GUARD_REDACT", "true").strip().lower() not in ("0", "false", "no", "off")
INSPECTOR = inspector_mod.build_inspector(emit)
# Replies worth inspecting: they carry what a tool returned.
INSPECTED_RESULT_METHODS = {"tools/call", "tasks/result", "tasks/get"}
# Replies that only describe the server: never carry device data.
NO_REDACT_METHODS = {"initialize", "ping", "tools/list", "prompts/list", "resources/list", "resources/templates/list"}


def read_reply(body: bytes, content_type: str):
    """The single JSON-RPC reply in a response body (plain JSON or one SSE event), else None.
    Tolerant of raw control characters inside strings: pyATS emits them."""
    text = body.decode("utf-8", errors="replace")
    if "text/event-stream" in content_type:
        datas = [ln[5:].strip() for ln in text.splitlines() if ln.startswith("data:")]
        datas = [d for d in datas if d]
        if len(datas) != 1:
            return None
        text = datas[0]
    try:
        data = json.loads(text, strict=False)
    except ValueError:
        return None
    return data if isinstance(data, dict) else None


def parse(body: bytes) -> list[dict]:
    """The JSON-RPC messages in a request body (a single one, or a batch)."""
    try:
        data = json.loads(body) if body else None
    except ValueError:
        return []
    return [m for m in (data if isinstance(data, list) else [data]) if isinstance(m, dict)]


def describe(messages: list[dict]) -> list[dict]:
    """Method and tool name only: what goes in the log. Never arguments."""
    out = []
    for m in messages:
        item = {"method": m.get("method")}
        if m.get("method") == "tools/call" and isinstance(m.get("params"), dict):
            item["tool"] = m["params"].get("name")
        out.append(item)
    return out


def tool_result(message_id, text: str) -> JSONResponse:
    """A tool-call answer the model reads as a failure ("isError"), not a protocol error."""
    return JSONResponse({"jsonrpc": "2.0", "id": message_id,
                         "result": {"content": [{"type": "text", "text": text}], "isError": True}})


REFUSALS = {
    "deny": "Not run: the Duo push for {tool} on {target} was denied. Nothing was changed.",
    "timeout": "Not run: nobody approved the Duo push for {tool} on {target} within {seconds} seconds. Nothing was changed.",
    "unavailable": "Not run: Duo approval for {tool} is unavailable ({reason}). Dangerous tools are blocked when approval cannot be obtained. Nothing was changed.",
}


@asynccontextmanager
async def lifespan(app: Starlette):
    app.state.client = httpx.AsyncClient(
        timeout=httpx.Timeout(UPSTREAM_TIMEOUT, connect=5.0), follow_redirects=False
    )
    emit(event="start", upstream=UPSTREAM_URL, duo_mode=APPROVER.mode,
         gated_tools=sorted(POLICY.tools), duo_timeout_seconds=POLICY.timeout_seconds,
         redaction=REDACT, ai_defense_mode=INSPECTOR.mode, ai_defense_fail_closed=INSPECTOR.fail_closed)
    yield
    await app.state.client.aclose()
    await INSPECTOR.client.aclose()


async def health(_: Request) -> Response:
    return PlainTextResponse("ok")


async def proxy(request: Request) -> Response:
    user = request.headers.get("x-authenticated-user", "").strip()
    if not user:
        emit(event="refused", reason="missing_identity", method=request.method)
        return JSONResponse({"error": "missing_identity"}, status_code=401)

    body = await request.body()
    if len(body) > MAX_BODY_BYTES:
        return JSONResponse({"error": "request_too_large"}, status_code=413)
    raw_messages = parse(body)
    messages = describe(raw_messages)
    started = time.monotonic()
    base = {
        "event": "mcp_request",
        "user": user,
        "groups": request.headers.get("x-authenticated-groups"),
        "http_method": request.method,
        "messages": messages,
    }

    # ---- AI Defense: inspect what the model is asking for, before anyone is
    # ---- asked to approve it. Applies to every tool, not only the gated ones.
    inspect_call = None
    if INSPECTOR.enabled_for("response") and request.method == "POST" and len(raw_messages) == 1 \
            and raw_messages[0].get("method") in INSPECTED_RESULT_METHODS \
            and isinstance(raw_messages[0].get("params"), dict):
        inspect_call = raw_messages[0]
    if INSPECTOR.enabled_for("request") and request.method == "POST":
        for m in raw_messages:
            if m.get("method") == "tools/call" and isinstance(m.get("params"), dict):
                outcome = await INSPECTOR.check("request", user, m["params"].get("name"), m)
                if outcome.blocked:
                    emit(**base, blocked=True, reason="ai_defense_request",
                         latency_ms=round((time.monotonic() - started) * 1000))
                    return tool_result(m.get("id"), outcome.text)

    # ---- Duo approval for the tools in policy.yaml ------------------------
    gated = [m for m in raw_messages if m.get("method") == "tools/call"
             and isinstance(m.get("params"), dict) and m["params"].get("name") in POLICY.tools]
    if gated:
        if len(raw_messages) > 1:
            # A batch hides which call was approved. Refuse rather than guess.
            emit(**base, blocked=True, reason="gated_tool_in_batch")
            return tool_result(gated[0].get("id"), "Not run: dangerous tools cannot be called inside a batch request.")
        call = gated[0]
        tool = call["params"]["name"]
        fields = policy_mod.summarize(tool, POLICY.tools[tool], call["params"].get("arguments"))
        t0 = time.monotonic()
        decision = await APPROVER.approve(user, fields, POLICY.push_type, POLICY.timeout_seconds)
        emit(event="duo_decision", user=user, tool=tool, target=fields["Target"], result=decision.result,
             reason=decision.reason, txid=decision.txid, mode=APPROVER.mode,
             latency_ms=round((time.monotonic() - t0) * 1000), push=fields)
        if decision.result != "allow":
            emit(**base, blocked=True, reason=f"duo_{decision.result}", duo=decision.result,
                 latency_ms=round((time.monotonic() - started) * 1000))
            return tool_result(call.get("id"), REFUSALS[decision.result].format(
                tool=tool, target=fields["Target"], seconds=int(POLICY.timeout_seconds), reason=decision.reason))
        base["duo"] = "allow"

    headers = {
        k: v for k, v in request.headers.items()
        if k.lower() not in _DROP_REQUEST_HEADERS and not k.lower().startswith("x-authenticated-")
    }
    headers["authorization"] = f"Bearer {UPSTREAM_TOKEN}"
    upstream_req = request.app.state.client.build_request(
        request.method, UPSTREAM_URL, headers=headers, content=body or None
    )
    try:
        upstream = await request.app.state.client.send(upstream_req, stream=True)
    except httpx.HTTPError as exc:
        emit(**base, upstream_status=None, error=type(exc).__name__,
             latency_ms=round((time.monotonic() - started) * 1000))
        return JSONResponse({"error": "upstream_unavailable"}, status_code=502)

    emit(**base, upstream_status=upstream.status_code,
         latency_ms=round((time.monotonic() - started) * 1000))
    response_headers = {k: v for k, v in upstream.headers.items() if k.lower() not in _DROP_RESPONSE_HEADERS}

    # ---- Results: remove secrets first, then AI Defense inspects what is left (so
    # ---- secrets never go to Cisco's cloud). Needs the whole reply, so only for
    # ---- tool results; everything else streams.
    # Every reply except pure metadata is cleaned: results can also arrive through
    # tasks/get (polling a background call) or resources/read, not only tools/call.
    redact_call = REDACT and request.method == "POST" and any(
        m.get("method") not in NO_REDACT_METHODS for m in raw_messages)
    if (inspect_call is not None or redact_call) and upstream.status_code == 200:
        reply_bytes = await upstream.aread()
        await upstream.aclose()
        content_type = upstream.headers.get("content-type", "")
        calls = [m for m in raw_messages if m.get("method") not in NO_REDACT_METHODS]
        if redact_call:
            try:
                reply_bytes, counts = redactor_mod.redact_body(reply_bytes, content_type)
            except redactor_mod.Unredactable as exc:
                emit(event="redaction", user=user, tool=(calls[0].get("params") or {}).get("name") if calls else None,
                     decision="withheld", error=str(exc))
                return tool_result(calls[0].get("id") if calls else None,
                                   "Withheld: this result could not be checked for secrets, so it was not shown.")
            if counts:
                emit(event="redaction", user=user, decision="redacted", rules=counts, total=sum(counts.values()),
                     tool=(calls[0].get("params") or {}).get("name") if calls else None)
        reply = read_reply(reply_bytes, content_type)
        if redact_call and isinstance(reply, dict) and isinstance(reply.get("result"), dict):
            res = reply["result"]
            emit(event="mcp_result_shape", user=user, method=calls[0].get("method") if calls else None,
                 keys=sorted(res)[:12], status=res.get("status"), has_content=bool(res.get("content")))
        if inspect_call is not None and not (
                inspect_call.get("method") == "tasks/get"
                and not (isinstance(reply, dict) and isinstance(reply.get("result"), dict)
                         and (reply["result"].get("content") or reply["result"].get("structuredContent")))):
            if reply is not None and "result" in reply and not (isinstance(reply["result"], dict) and reply["result"].get("isError")):
                tool_name = (inspect_call.get("params") or {}).get("name")
                outcome = await INSPECTOR.check("response", user, tool_name,
                                                inspector_mod.response_message(inspect_call, reply["result"]))
                if outcome.blocked:
                    emit(event="mcp_response_withheld", user=user, tool=tool_name, reason="ai_defense_response")
                    return tool_result(inspect_call.get("id"), outcome.text)
            elif reply is None:
                # A reply we cannot parse as one JSON-RPC message cannot be inspected.
                if INSPECTOR.modes["response"] == "block" and INSPECTOR.fail_closed:
                    emit(event="ai_defense", direction="response", user=user, mode=INSPECTOR.modes["response"],
                         decision="blocked_error", error="reply not inspectable (not a single JSON-RPC message)")
                    return tool_result(inspect_call.get("id"), "Withheld: this result could not be inspected by Cisco AI Defense.")
                emit(event="ai_defense", direction="response", user=user, mode=INSPECTOR.modes["response"],
                     decision="allowed_error", error="reply not inspectable (not a single JSON-RPC message)")
        return Response(content=reply_bytes, status_code=upstream.status_code, headers=response_headers)
    return StreamingResponse(
        upstream.aiter_raw(),
        status_code=upstream.status_code,
        headers=response_headers,
        background=BackgroundTask(upstream.aclose),
    )


app = Starlette(
    lifespan=lifespan,
    routes=[
        Route("/healthz", health, methods=["GET"]),
        Route("/mcp", proxy, methods=["GET", "POST", "DELETE"]),
    ],
)
