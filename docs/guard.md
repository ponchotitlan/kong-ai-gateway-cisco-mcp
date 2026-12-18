# cisco-guard

[📖 Overview](../README.md) · [🏗️ Architecture](architecture.md) · [🔧 Implementation](implementation.md) · [🚀 Run it yourself](run-it-yourself.md) · [🔐 Duo](duo.md) · **🧩 cisco-guard** · [🛡️ AI Defense](ai-defense.md) · [📊 Observability](observability.md)

A small service between Kong and the pyATS MCP server. Kong decides **who**
may call **which tool**; `cisco-guard` is where Cisco-specific checks run before
a call reaches the network tooling.

```
Claude Code ──► Kong AI Gateway ──► cisco-guard ──► pyats-mcp
                OIDC + Duo proof     (this)          (needs its bearer token)
                tool ACL by group
```

## What it does

1. **Removes secrets from tool results.** See [Secret redaction](#secret-redaction).
2. **Inspects tool calls and results with Cisco AI Defense**, first, for every
   tool. See [AI Defense](ai-defense.md).
3. **Asks for a Duo push before dangerous tools run.** See
   [Duo approval](#duo-approval). A call AI Defense blocked never reaches the push.
4. **Supplies pyATS's bearer token.** The pyATS image refuses every request
   without `Authorization: Bearer $PYATS_MCP_HTTP_TOKEN`. Kong strips the user's
   own token and can't add another, so the guard does. The token exists only in
   `.env`, in the guard and in pyATS, never in Konnect or in a client. The
   caller's own `Authorization` header is dropped, never forwarded.
5. **Logs JSON lines**, for Vector and Splunk: one per request, and one per
   approval decision:

   ```json
   {"ts":"2026-12-17T11:25:50Z","source":"cisco-guard","event":"mcp_request",
    "user":"netops-admin-user","groups":"...","http_method":"POST",
    "messages":[{"method":"tools/call","tool":"pyats_configure_device"}],
    "upstream_status":200,"latency_ms":564}
   ```

   It records who, which method and tool, the status and the time. It never
   records tool arguments, results or any token.
6. **Passes everything else through unchanged**, including streamed replies.


## Secret redaction

Every reply to a tool call is scanned for secrets before the model sees it, so a
`show running-config` comes back with the value removed and the line kept:

```
username admin privilege 15 secret 9 <redacted>
enable password <redacted>
snmp-server community <redacted> RO
```

Covered: `password`/`secret` (any encryption type, enable and line passwords),
TACACS+/RADIUS keys, `key-string`, OSPF and other authentication keys, crypto
pre-shared keys, SNMP communities and SNMPv3 auth/priv keys, WPA keys, PEM private
keys, bearer tokens, and fields named `password`, `secret`, `token`, `api_key`,
`community` and similar in JSON or `name: value` output. See
[guard/redactor.py](../guard/redactor.py).

- **Order:** redaction runs first, then the AI Defense result check, so secrets do
  not go to Cisco's cloud either.
- **Where:** every reply except pure metadata (`initialize`, `ping`, the `*/list`
  calls). That includes `tools/call`, results delivered by polling a background
  task (`tasks/get`, which is how Claude Code receives a long call), `resources/read`
  and results inside a batch.
- **Fail closed:** a reply that is not JSON the guard can walk is withheld, not
  passed on unchecked.
- **Logs:** one `event: redaction` line per reply with the rule counts and the
  total, never a value. `event: mcp_result_shape` records only the keys and status
  of each result, to show how a result reached the client. Request logs never contain arguments or results.
- **Switch:** `GUARD_REDACT=false` in `.env` turns it off (the default is on).
- **Limits.** This is pattern matching. A secret in a format it doesn't know is not
  removed, and a secret the user types into the *request* (a config command) is
  not changed, because that command has to run as written. Redaction also applies to
  every role: an admin who needs the real value reads it on the device. Add a
  pattern to `_RULES` for a format your devices use.
- **Not covered:** the server-to-client event stream (`GET`), which pyATS doesn't use
  for results.

## AI Defense

Every `tools/call` is inspected by Cisco AI Defense twice, the request before
anything else happens and the result before the model sees it, in `off`,
`monitor` or `block` mode. A call it blocks never reaches the Duo push. Modes,
failure behaviour, the tool-definition scan and the injection demo are in
[docs/ai-defense.md](ai-defense.md).

## Duo approval

[guard/policy.yaml](../guard/policy.yaml) lists the tools that need a push:
the 12 that change a device or run code (`pyats_configure_*`,
`pyats_rollback_config`, `pyats_clean_device`, `pyats_run_linux_command`,
`pyats_rest_request`, `pyats_run_dynamic_test`, `pyats_run_blitz`,
`pyats_run_robot`, `pyats_xpresso_request`). Read-only tools and the
`pyats_testbed_*` tools (they change this server's device list, not a device)
are not gated.

```mermaid
sequenceDiagram
    autonumber
    participant C as Claude Code
    participant K as Kong
    participant G as cisco-guard
    participant D as Duo
    participant P as pyATS
    C->>K: tools/call pyats_configure_device (admin token)
    K->>G: allowed: right role, Duo proof in the token
    G->>D: push to the logged-in user: tool, device, first lines
    D-->>G: approved / denied / no answer
    alt approved
        G->>P: the exact request (with pyATS's token)
        P-->>C: the result
    else denied, timeout, or Duo unreachable
        G-->>C: "Not run: ... Nothing was changed."
    end
```

- **Who is asked:** the user Kong authenticated (`X-Authenticated-User`, the
  Keycloak username). That must equal the Duo username.
- **What the push shows:** `Tool`, `Target` (the device) and `Details` (the
  first two lines of the command or config, `(+N more lines)` after that).
  Lines that look like credentials (`password`, `secret`, `key`, `community`,
  `token`, …) are replaced by `[redacted line]` and never sent to Duo.
  Query strings in URLs are cut. This text goes to Duo and into the guard's
  log, so what you approve is on record.
- **The approval covers the whole request.** The guard forwards the exact bytes
  it described, but a push can only show a few lines: someone approving a
  50-line config sees two. Read the "+N more lines" note and treat a large
  change as a reason to deny and ask for a smaller one.
- **Fail closed.** Denied, no answer in 45 s, Duo unreachable, the user not
  enrolled, Duo keys missing, or a gated call inside a batch: the call is not
  forwarded. The model gets a normal tool error ("Not run: ... Nothing was
  changed.") so it can tell the user, rather than a protocol error.
- **One push per call.** No approval is remembered. A client retry after a
  timeout sends another push.
- **Kong waits 60 s.** The guard gives up at 45 s (`duo.timeout_seconds`,
  at most 58) so the refusal arrives before Kong times out.

Changing the list is editing `policy.yaml` and `docker compose restart cisco-guard`.

### Testing it

| Script | Phone? | What it proves |
|---|---|---|
| [guard/tests/run-unit-tests.sh](../guard/tests/run-unit-tests.sh) | no | What a push shows: tool, device, lines, redaction, clipping; AI Defense verdict parsing, modes and error handling |
| [guard/tests/test-approval.sh](../guard/tests/test-approval.sh) | no | With a mock Duo: allow forwards; deny, timeout, Duo down and Duo not configured all refuse and never reach pyATS; read-only tools pass even when Duo is down; batches refused; no secret in the log |
| [guard/tests/test-redaction.sh](../guard/tests/test-redaction.sh) | no | A stand-in server returns a config with secrets: none reach the model or the log, lines keep their shape, clean output and the reply id are untouched, batches are covered, `GUARD_REDACT=false` disables it |
| [guard/tests/test-ai-defense.sh](../guard/tests/test-ai-defense.sh) | no | With the mock AI Defense and a stand-in MCP server: monitor logs without blocking; block withholds an injected result and refuses an injected request before it reaches the server; no Duo push for a blocked call; fail closed / fail open; per-direction modes; off sends nothing |
| [guard/tests/real-push.sh](../guard/tests/real-push.sh) | **yes** | One real push for a harmless call on a device that doesn't exist |

`GUARD_DUO_MODE=mock` (with `DUO_MOCK_RESULT=allow|deny|timeout|down`) in `.env`
runs the whole stack with a pretend Duo, for demos without a phone.

## Trust model

The guard has **no published port**. Only containers on the compose network can
reach it, and Kong is the only one meant to. It refuses a request without the
`X-Authenticated-User` header Kong sets, but that header is not a secret: the
network boundary is what keeps others out. So do not attach other containers to
the `kong-workshop` network that you don't trust, and don't publish the port.

## Run it

```bash
docker compose build cisco-guard
docker compose up -d cisco-guard
./konnect/create-mcp-acl.sh     # points the pyats-tools MCP server at it
./guard/tests/test-guard.sh
```

`create-mcp-acl.sh` sets the server's upstream URL on every run
(`MCP_UPSTREAM_URL`, default `http://cisco-guard:8080/mcp`).

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| Claude Code keeps failing after the login, Kong logs `502 connection refused ... :8000` | Konnect still points at the old upstream. Run `./konnect/create-mcp-acl.sh`. |
| Push arrives and you approve it, but the model still says nobody approved it within 45 seconds | Fixed in the guard (it read the wrong field of Duo's status answer). If it ever returns, `docker logs cisco-guard \| grep duo_decision`: the `reason` ends with `(Duo's last status: …)`, the last thing Duo reported. `pushed` after you approved means the guard isn't understanding Duo's answer. |
| Push never arrives; the model says "Duo approval ... is unavailable (Duo could not send a push ...)" | Duo has no usable device for that username (it must equal the Keycloak username), or the **Kong MCP approvals** application's *User access* policy refuses the user. Check the reason in `docker logs cisco-guard \| grep duo_decision`. |
| "Authentications stepped up" for the user in Duo | Risk-based policy wants a stronger factor. Clear it in the Admin Panel, or relax the policy for this application; an automated push cannot enter a Verified Push code. |
| Every gated call says "Duo approval is not configured on the guard" | `DUO_AUTH_IKEY`, `DUO_AUTH_SKEY` and `DUO_AUTH_API_HOST` (or `DUO_API_HOST`) are empty in `.env`; then `docker compose up -d --force-recreate cisco-guard`. |
| 401 from the guard | No `X-Authenticated-User`: the request didn't come through Kong. |
| 401 from pyATS in the guard log (`upstream_status: 401`) | The guard and pyATS have different `PYATS_MCP_HTTP_TOKEN` values. `docker compose up -d --force-recreate cisco-guard pyats-mcp`. |
| 502 `upstream_unavailable` | pyATS is down or still starting: `docker logs pyats-mcp`. |
