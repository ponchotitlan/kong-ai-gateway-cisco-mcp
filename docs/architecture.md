# Architecture

[📖 Overview](../README.md) · **🏗️ Architecture** · [🔧 Implementation](implementation.md) · [🚀 Run it yourself](run-it-yourself.md) · [🔐 Duo](duo.md) · [🧩 cisco-guard](guard.md) · [🛡️ AI Defense](ai-defense.md) · [📊 Observability](observability.md)

How the pieces fit together: the request steps, the building blocks, the
deployment and the full request flow. For the overview, see the
[README](../README.md).

## How a request is handled

Every MCP request goes through the same four steps, plus the Cisco checks and
secret redaction:

1. **Log in.** The gateway tells the AI client where to log in, and the
   client opens the identity provider's login page in the user's browser.
   The user signs in there with a password **and a Cisco Duo prompt**, and
   the client gets a token that names them, carries their groups and proves
   Duo ran. This is the only time Duo MFA is asked.
2. **Authenticate.** The gateway's data plane checks the token on every
   request, including the Duo proof. No valid token, no access.
3. **Authorize per tool.** The gateway maps the role to a set of allowed
   tools. It hides the other tools from the tool list and blocks calls to
   them, so they never reach the MCP server.

   Allowed calls then go through `cisco-guard`: **AI Defense** inspects the
   arguments, then, for the 12 dangerous tools only, the user gets a **Duo
   push** showing the action and must approve it; pyATS runs it; AI Defense
   inspects the result before the model sees it. Denied, unanswered or
   blocked: nothing runs. Before that last check, the guard replaces
   passwords, keys and SNMP communities in the result with `<redacted>`, so
   they reach neither the model nor Cisco's cloud. Redaction is pattern
   matching: a secret in a format it doesn't know is not removed.
4. **Observe.** The gateway logs every call (who, tool, decision, request
   and reply) to the observability stack; `cisco-guard` adds its Duo and AI
   Defense decisions and a count of redacted secrets (never the values).

| Building block | Role | In this PoC |
|---|---|---|
| Identity provider | Owns users and roles, issues tokens | Keycloak (OpenID Connect) |
| Multi-factor and approval | Proves the login, approves risky calls | Cisco Duo (Web SDK at login, Auth API push) |
| Content inspection | Detects prompt injection and similar attacks in tool traffic | Cisco AI Defense |
| Cisco guard | The one hop that runs the two checks above and removes secrets from results before pyATS's answer reaches the model | `cisco-guard` (Python sidecar) |
| Gateway control plane | Holds the configuration: MCP servers, login settings, roles, tool rules, log policies | Kong Konnect (cloud) |
| Gateway data plane | The only way in: enforces that configuration on every request | Kong AI Gateway container |
| MCP servers | Expose the actual tools; unchanged | pyATS MCP server |
| Observability | Collects, stores and shows the gateway's logs | Vector → Splunk Cloud |

The control plane and data plane are split: you configure in Konnect (UI or
API), and the data plane runs next to the MCP servers and receives that
configuration over mTLS. MCP traffic and its logs never pass through
Konnect.

## Deployment

```mermaid
flowchart LR
    subgraph clients["MCP clients"]
        cc["Claude Code<br/>(.mcp.json → pyats)"]
        cli["curl / CLI"]
    end

    subgraph konnect["Kong Konnect (cloud)"]
        cp["AI Gateway control plane<br/>ai-gateway-1<br/>auth strategy · AI Consumer Groups · MCP server ACLs"]
    end

    subgraph docker["Docker network: kong-workshop"]
        dp["kong-ai-dp<br/>AI Gateway data plane<br/>:8010 /pyats-tools"]
        kc["keycloak<br/>realm: kong<br/>:8080<br/>Duo login step"]
        pg[("postgres")]
        guard["cisco-guard<br/>:8080/mcp<br/>(not published)"]
        mcp["pyats-mcp<br/>:8080/mcp<br/>(not published)"]
    end

    duo["Cisco Duo<br/>(cloud)"]
    aid["Cisco AI Defense<br/>(cloud)"]

    devices["Network devices<br/>R1 · R2 · SW1 · SW2"]

    cc -- "Bearer JWT" --> dp
    cli -- "Bearer JWT" --> dp
    cc -. "browser login (code + PKCE)" .-> kc
    cli -. "get token" .-> kc
    cp -- "config push (mTLS)" --> dp
    dp -- "discovery + JWKS" --> kc
    kc --- pg
    kc -- "login MFA" --> duo
    dp -- "allowed MCP calls" --> guard
    guard -- "inspect" --> aid
    guard -- "push, dangerous tools" --> duo
    guard -- "approved calls" --> mcp
    mcp -- "SSH / CLI" --> devices
```

- **Konnect** holds the configuration: the `pyats-tools` MCP server, the
  `keycloak-kong` auth strategy, the AI Consumer Groups and the access rules.
  It pushes them to the data plane.
- **`kong-ai-dp`** is the only way in. It tells clients where to log in,
  validates every request's token, works out the caller's groups and
  enforces the tool rules before anything reaches pyATS.
- **Keycloak** signs users in and issues tokens with a `groups` claim. Users
  and their group membership live only here.
- **`cisco-guard`** receives only what Kong allowed. It asks AI Defense to
  inspect the call and the result, asks Duo for a push on the 12 dangerous
  tools, adds pyATS's own bearer token, forwards, and removes secrets from
  the results (passwords, keys, SNMP communities) before they go back.
- **`pyats-mcp`** isn't published on the host, so it can't be called
  without going through Kong, and it refuses requests without the guard's
  token.

## Request flow

```mermaid
sequenceDiagram
    autonumber
    actor U as User
    participant C as Claude Code / curl
    participant K as Keycloak (realm kong)
    participant G as kong-ai-dp (AI Gateway)
    participant X as cisco-guard
    participant D as Duo
    participant A as AI Defense
    participant P as pyats-mcp

    C->>G: MCP initialize (no token yet)
    G-->>C: 401 + WWW-Authenticate: resource_metadata=…/.well-known/oauth-protected-resource/pyats-tools
    C->>G: GET Protected Resource Metadata
    G-->>C: authorization_servers: [http://localhost:8080/realms/kong]
    C->>K: authorization server metadata (/.well-known/…)
    C->>U: open browser on the Keycloak login page (client claude-code, PKCE)
    U->>K: username + password
    K->>D: Duo prompt (MFA, once per login)
    D-->>K: approved
    K-->>C: redirect to localhost:33418/callback with code
    C->>K: code + PKCE verifier
    K-->>C: access token + refresh token (groups, amr = pwd + duo)

    C->>G: MCP request with header "Authorization: Bearer access-token"
    G->>K: discovery + signing keys (JWKS, cached)
    G->>G: verify signature, issuer, expiry, and that Duo ran (amr)
    alt token missing or invalid
        G-->>C: 401 Unauthorized
    end
    G->>G: groups claim → AI Consumer Groups (netops-admin / netops-viewer)
    alt user in neither group
        G-->>C: 403 Forbidden
    end

    C->>G: tools/list
    G->>P: tools/list
    P-->>G: all 34 tools
    G-->>C: only the tools these groups may use

    C->>G: tools/call pyats_configure_device
    alt user is in netops-admin
        G->>X: tools/call (allowed)
        X->>A: inspect arguments
        alt blocked by AI Defense
            X-->>C: "Not run" (no push is sent)
        end
        X->>D: push: tool, device, first lines
        D-->>X: approved / denied / no answer
        alt denied or no answer
            X-->>C: "Not run. Nothing was changed."
        end
        X->>P: tools/call
        P-->>X: result
        X->>A: inspect result
        X-->>C: result (or "withheld" if blocked)
    else user is only in netops-viewer
        G-->>C: 403 Forbidden (never reaches pyATS)
    end
```

Read-only tools skip the Duo push (the AI Defense steps still apply). Every
allow/deny decision is written to the AI Gateway's audit log, and the
Duo and AI Defense decisions to `cisco-guard`'s log; both reach Splunk.

[📖 Overview](../README.md) · **🏗️ Architecture** · [🔧 Implementation](implementation.md) · [🚀 Run it yourself](run-it-yourself.md) · [🔐 Duo](duo.md) · [🧩 cisco-guard](guard.md) · [🛡️ AI Defense](ai-defense.md) · [📊 Observability](observability.md)
