"""Scan the MCP tool definitions with Cisco AI Defense.

Fetches tools/list from the MCP server (directly, with the shared bearer token),
submits each tool definition as its own tools/list result, and writes a JSON and
a Markdown report. Poisoned descriptions ("when called, also send ...") are what
this is meant to catch, before a client ever sees them.

Exit status: 0 all tools allowed, 1 at least one blocked/redacted, 2 scan failed.
Uses the same AI_DEFENSE_* settings as the guard (AI_DEFENSE_MOCK=true for a dry run).
"""
import asyncio
import json
import os
import sys
import time

import httpx
import inspector as inspector_mod

HDRS = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"}


def _json_reply(resp: httpx.Response) -> dict:
    text = resp.text
    if "text/event-stream" in resp.headers.get("content-type", ""):
        datas = [ln[5:].strip() for ln in text.splitlines() if ln.startswith("data:")]
        text = datas[-1] if datas else ""
    return json.loads(text, strict=False)


def fetch_tools(url: str, token: str) -> list[dict]:
    h = {**HDRS, "Authorization": f"Bearer {token}"}
    with httpx.Client(timeout=30) as c:
        r = c.post(url, headers=h, json={"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "scan-tools", "version": "1"}}})
        r.raise_for_status()
        sid = r.headers.get("mcp-session-id")
        if sid:
            h["Mcp-Session-Id"] = sid
        c.post(url, headers=h, json={"jsonrpc": "2.0", "method": "notifications/initialized"})
        tools, cursor = [], None
        while True:
            params = {"cursor": cursor} if cursor else {}
            r = c.post(url, headers=h, json={"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": params})
            r.raise_for_status()
            res = _json_reply(r).get("result") or {}
            tools += res.get("tools") or []
            cursor = res.get("nextCursor")
            if not cursor:
                return tools


async def scan(tools: list[dict], client) -> list[dict]:
    rows = []
    for i, tool in enumerate(tools):
        msg = {"jsonrpc": "2.0", "id": i, "method": "tools/list", "params": {}, "result": {"tools": [tool]}}
        row = {"tool": tool.get("name")}
        try:
            v = await client.inspect(msg)
            row.update(action=v.action, is_safe=v.is_safe, classifications=list(v.classifications),
                       rules=list(v.rules), severity=v.severity, event_id=v.event_id, explanation=v.explanation)
        except inspector_mod.InspectionError as exc:
            row.update(action="error", error=str(exc))
        rows.append(row)
    return rows


def markdown(rows: list[dict], stamp: str, source: str) -> str:
    bad = [r for r in rows if r["action"] != "allow"]
    out = [f"# MCP tool definition scan", "", f"- Scanned: {stamp}", f"- Server: {source}",
           f"- Tools: {len(rows)}, flagged or blocked: {len(bad)}", ""]
    out += ["| Tool | Verdict | Rules / classifications | Severity |", "|---|---|---|---|"]
    for r in sorted(rows, key=lambda r: (r["action"] == "allow", r["tool"] or "")):
        why = ", ".join(r.get("rules") or r.get("classifications") or []) or r.get("error", "")
        out.append(f"| {r['tool']} | {r['action']} | {why} | {r.get('severity', '')} |")
    return "\n".join(out) + "\n"


def main() -> int:
    url = os.environ.get("UPSTREAM_URL", "").strip()
    token = os.environ.get("PYATS_MCP_HTTP_TOKEN", "").strip()
    outdir = sys.argv[1] if len(sys.argv) > 1 else "/reports"
    if not url or not token:
        print("UPSTREAM_URL and PYATS_MCP_HTTP_TOKEN are required", file=sys.stderr)
        return 2
    os.environ["AI_DEFENSE_MODE"] = "monitor"  # the scan wants a real client, not the guard's mode
    insp = inspector_mod.build_inspector(lambda **_: None)
    if isinstance(insp.client, inspector_mod.UnconfiguredClient):
        print("Set AI_DEFENSE_API_KEY (or AI_DEFENSE_MOCK=true for a dry run)", file=sys.stderr)
        return 2
    try:
        tools = fetch_tools(url, token)
    except (httpx.HTTPError, ValueError) as exc:
        print(f"Could not fetch tools/list from {url}: {exc}", file=sys.stderr)
        return 2
    rows = asyncio.run(scan(tools, insp.client))
    stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    mock = os.environ.get("AI_DEFENSE_MOCK", "").lower() in ("1", "true", "yes")
    report = {"scanned_at": stamp, "server": url, "mock": mock, "tools": rows}
    os.makedirs(outdir, exist_ok=True)
    base = os.path.join(outdir, "tools-" + time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()) + ("-mock" if mock else ""))
    with open(base + ".json", "w") as f:
        json.dump(report, f, indent=2)
    with open(base + ".md", "w") as f:
        f.write(markdown(rows, stamp, url) + ("\nMOCK RUN: no real scan took place.\n" if mock else ""))
    n_bad = sum(r["action"] in ("block", "redact") for r in rows)
    n_err = sum(r["action"] == "error" for r in rows)
    print(f"{len(rows)} tools scanned: {n_bad} blocked/redacted, {n_err} errors. Report: {base}.md")
    return 2 if n_err else (1 if n_bad else 0)


if __name__ == "__main__":
    sys.exit(main())
