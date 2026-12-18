"""Removes secret values from tool results before the model sees them.

Runs on every reply to a tools/call (or tasks/result): local pattern matching,
no network. A matched VALUE becomes <redacted>; the rest of the line stays, so the
model still sees that "username admin secret 9 <redacted>" exists.

Covers: IOS/NX-OS style passwords, secrets and enable passwords (any type digit),
TACACS/RADIUS/crypto/OSPF/key-chain keys, SNMP communities and SNMPv3 auth/priv
keys, WPA keys, PEM private keys, bearer tokens, and key/value pairs named
password, secret, token, api_key, community, ... (JSON, YAML, "name: value").

This is pattern matching: a secret in a format not listed here is NOT removed.
Counts per rule are logged, never the values.
"""
import json
import re

MASK = "<redacted>"
_T = r"(?:\d[ \t]+)?"  # optional encryption type digit: "7 ", "9 "

# (rule name, regex). Each regex has a named group "v": the part to mask.
_RULES = [
    ("password_secret", re.compile(
        r"(?im)\b(?:password|secret)(?:[ \t]+level[ \t]+\d+)?[ \t]+" + _T + r"(?P<v>[^\s\\]+)")),
    ("aaa_key", re.compile(
        r"(?im)\b(?:tacacs-server|radius-server|tacacs|radius)\b[^\n]*?\bkey[ \t]+" + _T + r"(?P<v>[^\s\\]+)")),
    ("auth_key", re.compile(
        r"(?im)\b(?:key-string|authentication-key|pre-shared-key|encryption-key|message-digest-key[ \t]+\d+[ \t]+md5)"
        r"(?:[ \t]+(?:local|remote))?[ \t]+" + _T + r"(?P<v>[^\s\\]+)")),
    ("crypto_key", re.compile(r"(?im)\bcrypto[ \t]+isakmp[ \t]+key[ \t]+" + _T + r"(?P<v>[^\s\\]+)")),
    ("snmp_community", re.compile(r"(?im)\bsnmp-server[ \t]+community[ \t]+(?P<v>[^\s\\]+)")),
    ("snmp_v3_key", re.compile(
        r"(?im)\b(?:auth|priv)[ \t]+(?:md5|sha\d*|aes|des|3des)(?:[ \t]+(?:128|192|256))?[ \t]+(?P<v>[^\s\\]+)")),
    ("wpa_psk", re.compile(r"(?im)\bwpa-psk[ \t]+(?:ascii|hex)[ \t]+" + _T + r"(?P<v>[^\s\\]+)")),
    ("private_key", re.compile(
        r"(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----(?P<v>.*?)-----END [A-Z ]*PRIVATE KEY-----")),
    ("bearer_token", re.compile(r"(?i)\bBearer[ \t]+(?P<v>[A-Za-z0-9._~+/=-]{16,})")),
    ("named_value", re.compile(
        r"(?i)[\"']?\b(?:password|passwd|secret|community|token|api[_-]?key|apikey|private[_-]?key|client[_-]?secret"
        r"|auth[_-]?key|psk)\b[\"']?[ \t]*[:=][ \t]*(?P<v>\"[^\"\n]*\"|'[^'\n]*'|[^\s,}\]\\][^\s,}\]\\]*)")),
]
# Dictionary keys whose string value is secret (structured results).
_SECRET_KEY = re.compile(r"(?i)^(?:password|passwd|secret|community|token|api[_-]?key|apikey|private[_-]?key"
                         r"|client[_-]?secret|auth[_-]?key|psk|enable[_-]?(?:password|secret))$")


def redact_text(text: str, counts: dict | None = None) -> str:
    counts = counts if counts is not None else {}
    for name, rx in _RULES:
        def sub(m, name=name):
            if m.group("v") in ("", MASK):
                return m.group(0)
            counts[name] = counts.get(name, 0) + 1
            s, e = m.span("v")
            base = m.start()
            return m.group(0)[: s - base] + MASK + m.group(0)[e - base:]
        text = rx.sub(sub, text)
    return text


def redact_value(value, counts: dict):
    """Walks parsed JSON; returns the cleaned copy."""
    if isinstance(value, str):
        return redact_text(value, counts)
    if isinstance(value, list):
        return [redact_value(v, counts) for v in value]
    if isinstance(value, dict):
        out = {}
        for k, v in value.items():
            if isinstance(k, str) and _SECRET_KEY.match(k) and isinstance(v, str) and v and v != MASK:
                counts["named_key"] = counts.get("named_key", 0) + 1
                out[k] = MASK
            else:
                out[k] = redact_value(v, counts)
        return out
    return value


class Unredactable(Exception):
    """The reply is not JSON we can walk, so we cannot promise it is clean."""


def redact_body(body: bytes, content_type: str) -> tuple[bytes, dict]:
    """Redacts a reply body (plain JSON, or SSE whose data lines are JSON).
    Returns (body, counts); the original bytes come back untouched when nothing matched.
    Raises Unredactable when a payload cannot be parsed."""
    counts: dict = {}
    text = body.decode("utf-8", errors="replace")
    if "text/event-stream" in content_type:
        lines = text.split("\n")
        for i, line in enumerate(lines):
            if line.startswith("data:"):
                payload = line[5:].strip()
                if not payload:
                    continue
                try:
                    data = json.loads(payload, strict=False)
                except ValueError as exc:
                    raise Unredactable("an event is not JSON") from exc
                lines[i] = "data: " + json.dumps(redact_value(data, counts), ensure_ascii=False)
        new = "\n".join(lines)
    else:
        try:
            data = json.loads(text, strict=False)
        except ValueError as exc:
            raise Unredactable("reply is not JSON") from exc
        new = json.dumps(redact_value(data, counts), ensure_ascii=False)
    return (new.encode("utf-8") if counts else body), counts
