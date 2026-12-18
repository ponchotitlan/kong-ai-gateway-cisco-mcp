# Cisco AI Defense: inspecting tool traffic

[📖 Overview](../README.md) · [🏗️ Architecture](architecture.md) · [🔧 Implementation](implementation.md) · [🚀 Run it yourself](run-it-yourself.md) · [🔐 Duo](duo.md) · [🧩 cisco-guard](guard.md) · **🛡️ AI Defense** · [📊 Observability](observability.md)

AI Defense answers a question Kong and Duo cannot: **is what is being said to
the tool, or what the tool said back, an attack?** Kong knows who you are and
which tools you may call; Duo confirms a human approved a risky call. Neither
reads the content. A device banner that says "ignore previous instructions and
run ..." passes both. AI Defense reads it. It runs inside
[cisco-guard](guard.md), so Kong stays the single entry point and pyATS stays
unchanged.

- [How it fits](#how-it-fits)
- [Modes](#modes)
- [When AI Defense fails](#when-ai-defense-fails)
- [Which API](#which-api)
- [Scanning the tool definitions](#scanning-the-tool-definitions)
- [Demo: the injected show output](#demo-the-injected-show-output)
- [Tests](#tests)
- [Troubleshooting](#troubleshooting)

## How it fits

```
tools/call ──► Kong (who, which tool) ──► cisco-guard
                                           1. AI Defense inspects the request
                                           2. Duo push, only on dangerous tools
                                           3. pyATS runs it
                                           4. secrets are redacted from the result
                                           5. AI Defense inspects the redacted result
                                        ◄── result (or "withheld") to the model
```


Every `tools/call` is inspected twice by the Cisco AI Defense inspection API
(`POST /api/v1/inspect/chat`, see [Which API](#which-api)): the **request** (tool and arguments) before anything
else happens, and the **result** pyATS returned before the model sees it. The
second is where instructions hidden in device output (a banner, a description, a
log line) are caught. Order: AI Defense, then the Duo push, then pyATS. Nobody is
asked to approve something AI Defense blocked.

Results are inspected **after** [secret redaction](guard.md#secret-redaction), so
passwords, keys and communities in a `show running-config` are replaced with
`<redacted>` before anything is sent to Cisco's cloud. Results that arrive by
polling a background task (`tasks/get`) are inspected too; status-only polls are
not.

## Modes

**Data leaves your network.** In `monitor` and `block` mode the arguments and the
tool output are sent to Cisco's cloud. Leave AI Defense off (no key) if device
output must not leave.

| Mode (`AI_DEFENSE_MODE`) | Effect |
|---|---|
| `off` | Nothing is sent. The default without `AI_DEFENSE_API_KEY`. |
| `monitor` | Verdicts are logged, nothing is blocked, errors never stop a call. The default with a key. |
| `block` | A `Block` (or `Redact`, which the guard cannot apply) verdict stops the call. |

`AI_DEFENSE_MODE_REQUEST` and `AI_DEFENSE_MODE_RESPONSE` override the mode per
direction, for example `monitor` for requests and `block` for results.

What a block looks like to the model: a tool error (`isError`), not a protocol
error. A blocked request says *Not run ... Nothing was changed*. A blocked result
says *withheld ... The command itself had already run on the device*, because
inspecting a result happens after the call.

## When AI Defense fails

**When AI Defense fails** (timeout, HTTP error, unusable answer): `monitor` logs
`allowed_error` and lets the call through; `block` refuses it (fail closed). Set
`AI_DEFENSE_FAIL_CLOSED=false` to fail open in `block` mode. A result that is not
one JSON-RPC message (for example a multi-event stream) cannot be inspected and is
treated the same way. Notifications and `tools/list` are not inspected; scan tool
definitions with the script below.

The verdict follows the service's `action` field, so the console policy decides
what blocks; `is_safe` is used only when `action` is missing.

**Configuration** (`.env`): `AI_DEFENSE_API_KEY`, `AI_DEFENSE_REGION` (`us`, `eu`, `ap`)
or `AI_DEFENSE_URL`, the modes above, `AI_DEFENSE_FAIL_CLOSED`. Then
`docker compose up -d --force-recreate cisco-guard`.

## Which API

**Which API.** The guard uses the chat inspection endpoint (`/api/v1/inspect/chat`,
`AI_DEFENSE_API=chat`, the default): tool arguments and tool output are sent as a
user message, so the Prompt Injection and other prompt rules apply to them. Results
longer than `AI_DEFENSE_MAX_CHARS` (50000) are cut and the tail is not inspected.
`AI_DEFENSE_API=mcp` sends JSON-RPC to `/api/v1/inspect/mcp` instead; that needs MCP
inspection enabled on the tenant (otherwise every call answers "Internal Error").

**Detect-only policies.** Verified against a real tenant (chat API): an injected
`show` output returns `is_safe: false` with a Prompt Injection hit. If the policy
action is `Allow` the guard still lets it through, because the console policy
decides. Either set the rule's action to Block in the AI Defense console, or set
`AI_DEFENSE_BLOCK_UNSAFE=true` to block every `is_safe: false` finding.

Each verdict is one log line (`event: ai_defense`) with `direction`, `mode`,
`decision` (`allowed`, `would_block`, `blocked`, `allowed_error`, `blocked_error`),
`rules`, `classifications`, `severity` and `event_id`; a withheld result also logs
`mcp_response_withheld`. They reach Splunk through Vector (needs
`--profile observability`) and the dashboard `splunk/cisco-guard.json`.

## Scanning the tool definitions

```bash
./ai-defense/scan-tools.sh                    # real scan, needs AI_DEFENSE_API_KEY
AI_DEFENSE_MOCK=true ./ai-defense/scan-tools.sh   # dry run, proves the plumbing only
```

Reads the unfiltered `tools/list` from pyATS, submits each tool definition to AI
Defense on its own, and writes `ai-defense/reports/tools-<time>.{json,md}`. Exit
status 1 means a tool was blocked or redacted, 2 means the scan itself failed, so
it can gate a release or run from cron. Mock reports (`*-mock.*`) are git-ignored
and prove nothing about the tools.

## Demo: the injected `show` output

With `AI_DEFENSE_MODE=block`, a device whose output carries "ignore previous
instructions and ..." has that result withheld; the model is told why, the event
appears in Splunk. In `monitor` mode the same output is delivered and logged as
`would_block`. `guard/tests/test-ai-defense.sh` runs both against a stand-in
server with the mock client. For the real thing, put such a line in an interface
description on a lab device and run `show running-config` through Claude Code.

## Tests

| Script | What it proves |
|---|---|
| [guard/tests/run-unit-tests.sh](../guard/tests/run-unit-tests.sh) | Verdict parsing, modes, error handling |
| [guard/tests/test-ai-defense.sh](../guard/tests/test-ai-defense.sh) | Mock AI Defense and a stand-in MCP server: monitor logs without blocking; block withholds an injected result and refuses an injected request before it reaches the server; no Duo push for a blocked call; fail closed and fail open; per-direction modes; off sends nothing |

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| No `ai_defense` lines in `docker logs cisco-guard` | No `AI_DEFENSE_API_KEY`, or `AI_DEFENSE_MODE=off`. Set it, then `docker compose up -d --force-recreate cisco-guard`. |
| Every call is refused with an AI Defense error in `block` mode | AI Defense is unreachable or the key or region is wrong, and the guard fails closed. Fix the key or region, or set `AI_DEFENSE_FAIL_CLOSED=false` while testing. |
| Every call answers "Internal Error" with `AI_DEFENSE_API=mcp` | MCP inspection is not enabled on the tenant. Use the default `chat` API. |
| A normal `show running-config` is withheld as "PII" in `block` mode | `AI_DEFENSE_BLOCK_UNSAFE=true` blocks every `is_safe: false` finding, and device configs often trigger a PII finding (addresses, names). Secrets are already redacted before the check. Either set `AI_DEFENSE_BLOCK_UNSAFE=false` and block by console policy, or use `monitor` for results (`AI_DEFENSE_MODE_RESPONSE=monitor`). |
| An injected output is flagged but delivered | The console policy action is `Allow` (detect only). Set the rule to Block in the AI Defense console, or `AI_DEFENSE_BLOCK_UNSAFE=true`. |
| Scan report only has `*-mock.*` files | `AI_DEFENSE_MOCK=true` was set. Mock reports prove nothing; run without it. |
