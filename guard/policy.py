"""Loads policy.yaml and builds the text a Duo push shows for a tool call."""
import re
from dataclasses import dataclass, field

import yaml

# A line that looks like it carries a credential is never sent to Duo.
_SECRET_LINE = re.compile(r"(?i)(passw|secret|key|community|token|credential|snmp)")
_QUERY = re.compile(r"\?\S*")
MAX_TARGET = 80
MAX_DETAIL = 160
SHOWN_LINES = 2


@dataclass(frozen=True)
class ToolRule:
    target: tuple[str, ...] = ()
    detail: tuple[str, ...] = ()


@dataclass(frozen=True)
class Policy:
    timeout_seconds: float = 45.0
    push_type: str = "MCP tool call"
    tools: dict[str, ToolRule] = field(default_factory=dict)


def load(path: str) -> Policy:
    with open(path, encoding="utf-8") as fh:
        raw = yaml.safe_load(fh) or {}
    duo = raw.get("duo") or {}
    tools = {}
    for name, rule in (raw.get("tools") or {}).items():
        rule = rule or {}
        tools[str(name)] = ToolRule(
            target=tuple(rule.get("target") or ()), detail=tuple(rule.get("detail") or ())
        )
    timeout = float(duo.get("timeout_seconds", 45))
    if not 5 <= timeout <= 58:
        raise ValueError("duo.timeout_seconds must be between 5 and 58 (Kong gives up at 60)")
    return Policy(timeout_seconds=timeout, push_type=str(duo.get("push_type", "MCP tool call")), tools=tools)


def _as_lines(value) -> list[str]:
    if value is None:
        return []
    items = value if isinstance(value, (list, tuple)) else [value]
    lines = []
    for item in items:
        for line in str(item).splitlines():
            line = line.strip()
            if line:
                lines.append(line)
    return lines


def _clip(text: str, limit: int) -> str:
    return text if len(text) <= limit else text[: limit - 1] + "…"


def summarize(tool: str, rule: ToolRule, arguments: dict | None) -> dict[str, str]:
    """What the user is asked to approve. Keys become the push's fields."""
    args = arguments if isinstance(arguments, dict) else {}

    targets = [t for key in rule.target for t in _as_lines(args.get(key))]
    if targets:
        shown = ", ".join(targets[:5]) + (f" (+{len(targets) - 5} more)" if len(targets) > 5 else "")
        target = _clip(shown, MAX_TARGET)
    else:
        target = "not specified"

    # One "line" per detail argument that is a single value (method, url),
    # otherwise the real lines of a multi-line argument (config commands).
    detail_values = [args.get(k) for k in rule.detail]
    lines = []
    if len(rule.detail) > 1:
        joined = " ".join(str(v) for v in detail_values if v is not None)
        lines = [joined] if joined else []
    else:
        lines = _as_lines(detail_values[0]) if detail_values else []
    lines = [_QUERY.sub("?…", ln) for ln in lines]

    out = {"Tool": tool, "Target": target}
    if rule.detail:
        shown_lines = [("[redacted line]" if _SECRET_LINE.search(ln) else ln) for ln in lines[:SHOWN_LINES]]
        text = "; ".join(shown_lines) if shown_lines else "(empty)"
        text = _clip(text, MAX_DETAIL)
        if len(lines) > SHOWN_LINES:
            text += f" (+{len(lines) - SHOWN_LINES} more lines)"
        out["Details"] = text
    return out
