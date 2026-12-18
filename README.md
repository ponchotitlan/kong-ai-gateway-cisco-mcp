# NetOps with Kong AI Gateway and Cisco MCP servers

[![Kong AI Gateway](https://img.shields.io/badge/Kong_AI_Gateway-2.3.1-003459?style=flat&logo=kong&logoColor=white)](https://konghq.com/products/kong-ai-gateway)
[![Kong Konnect](https://img.shields.io/badge/Kong_Konnect-cloud-003459?style=flat&logo=kong&logoColor=white)](https://cloud.konghq.com)
[![Keycloak](https://img.shields.io/badge/Keycloak-26.4.5-4D4D4D?style=flat&logo=keycloak&logoColor=white)](https://www.keycloak.org)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-17-4169E1?style=flat&logo=postgresql&logoColor=white)](https://www.postgresql.org)
[![Docker Compose](https://img.shields.io/badge/Docker_Compose-2496ED?style=flat&logo=docker&logoColor=white)](https://docs.docker.com/compose/)
[![MCP](https://img.shields.io/badge/MCP-Model_Context_Protocol-000000?style=flat&logo=modelcontextprotocol&logoColor=white)](https://modelcontextprotocol.io)
[![pyATS](https://img.shields.io/badge/Cisco_pyATS-MCP_server-049FD9?style=flat&logo=cisco&logoColor=white)](https://github.com/automateyournetwork/pyATS_MCP)
[![Claude Code](https://img.shields.io/badge/Claude_Code-D97757?style=flat&logo=claude&logoColor=white)](https://claude.com/claude-code)
[![OpenID Connect](https://img.shields.io/badge/OpenID_Connect-F78C40?style=flat&logo=openid&logoColor=white)](https://openid.net/connect/)
[![Vector](https://img.shields.io/badge/Vector-0.49.0-6E46DC?style=flat&logo=datadog&logoColor=white)](https://vector.dev)
[![Splunk Cloud](https://img.shields.io/badge/Splunk_Cloud-HEC-000000?style=flat&logo=splunk&logoColor=white)](https://www.splunk.com/en_us/products/splunk-cloud-platform.html)
[![Bash](https://img.shields.io/badge/Bash-4EAA25?style=flat&logo=gnubash&logoColor=white)](https://www.gnu.org/software/bash/)

A proof of concept for running AI-driven network operations safely: Kong AI
Gateway sits between AI assistants and Cisco MCP servers and decides **who**
may use **which tools**, and records **what they did**. The first use case
is the [pyATS MCP server](https://github.com/automateyournetwork/pyATS_MCP).

**📖 Overview** · [🚀 Run it yourself](docs/run-it-yourself.md) · [🔐 Duo](docs/duo.md) · [🧩 cisco-guard](docs/guard.md) · [🛡️ AI Defense](docs/ai-defense.md) · [📊 Observability](docs/observability.md)

- [Why this PoC](#why-this-poc)
- [General architecture](#general-architecture)
- [Use case: the pyATS MCP server](#use-case-the-pyats-mcp-server)
- [What's in here](#whats-in-here)
- [Next steps](#next-steps)

## Why this PoC

AI assistants such as Claude Code can now operate a network through **MCP
servers**. An MCP server exposes tools like "run a show command" or
"configure a device", and the model decides when to call them. That's
powerful, and it raises the questions every NetOps team asks about any
access to its devices:

| Question | Without a gateway | With Kong AI Gateway |
|---|---|---|
| **Who is calling?** | The MCP server usually doesn't know | Every request carries a token from the corporate identity provider |
| **Does a human approve a dangerous call?** | Whoever holds a session can run any tool their role allows | Config-changing and code-running tools need a **Duo push** to the logged-in user first; denied or unanswered calls never reach the network ([docs/guard.md](docs/guard.md)) |
| **Is it really them?** | A password, or a copied token | Login is password **plus Cisco Duo**; Kong refuses tokens without proof that Duo ran ([docs/duo.md](docs/duo.md)) |
| **Is the content safe?** | Nobody reads what goes into a tool or comes back, so a hidden instruction in a device banner reaches the model | **Cisco AI Defense** inspects tool arguments and results; in `block` mode the call or result is stopped ([docs/ai-defense.md](docs/ai-defense.md)) |
| **Do secrets reach the model?** | `show running-config` returns every password, key and SNMP community to the model, the chat history and the provider | `cisco-guard` replaces them with `<redacted>` in every tool result before the model sees them ([docs/guard.md](docs/guard.md#secret-redaction)) |
| **What may they do?** | Every client sees every tool, including config changes | Each role sees and can call only its tools; the rest are blocked before they reach the server |
| **What happened?** | Scattered, per-server logs, if any | One record per tool call: when, who, which tool, arguments, reply, allowed or denied |

Two Cisco services supply signals that Kong does not produce itself, and Kong
stays the single entry point that enforces them: **Duo** (login and approval)
and **AI Defense** (content inspection). Duo MFA happens **once, at login**; a
push is required **only on the listed dangerous tools**, one per call. It is
not MFA on every request.

The goal of this PoC is to show that these controls can live **in the
gateway, not in each MCP server**. The MCP servers stay unchanged, users and
roles stay in the identity provider, and adding another MCP server means
reusing the same login, the same kind of rules and the same dashboards.

## General architecture

```mermaid
flowchart LR
    clients["🤖 <b>AI clients</b><br/>Claude Code · agents · CLI"]

    subgraph idp["Identity"]
        direction TB
        kc["🔑 <b>Keycloak</b><br/><i>users and roles</i>"]
        duo1["📱 <b>Cisco Duo</b><br/><i>MFA at login</i>"]
        kc <--> duo1
    end

    subgraph gw["Kong AI Gateway"]
        direction TB
        cp["☁️ <b>Control plane</b><br/>Kong Konnect<br/><i>configuration</i>"]
        dp["🛡️ <b>Data plane</b><br/>authenticate (token + Duo proof) → authorize tool → log"]
        cp -- "config push" --> dp
    end

    subgraph servers["Cisco side"]
        direction TB
        guard["🧩 <b>cisco-guard</b><br/>① AI Defense inspects<br/>② Duo push, dangerous tools only"]
        pyats["pyATS MCP"]
        more["more MCP servers<br/><i>future use cases</i>"]
        guard --> pyats
    end

    aid["🛡️ <b>Cisco AI Defense</b><br/><i>request and result inspection</i>"]
    duo2["📱 <b>Cisco Duo</b><br/><i>push approval</i>"]
    net["🌐 <b>Network</b><br/>devices and platforms"]
    obs["📊 <b>Observability</b><br/>Vector · Splunk Cloud"]

    clients -. "① log in (password + Duo)" .-> idp
    clients -- "② MCP request + token" --> dp
    dp -. "verify token" .-> kc
    dp -- "③ allowed calls only" --> guard
    guard <--> aid
    guard <--> duo2
    servers --> net
    dp -- "④ one record per call" --> obs
    guard -- "④ Duo and AI Defense decisions" --> obs
```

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

## Use case: the pyATS MCP server

### The scenario

[Cisco pyATS](https://developer.cisco.com/pyats/) is Cisco's network test
and automation framework. The
[pyATS MCP server](https://github.com/automateyournetwork/pyATS_MCP) turns it into
nine MCP tools, from read-only ones like `show` commands to ones that change
the network, like pushing configuration.

A NetOps team has two kinds of people: **viewers**, who troubleshoot, and
**admins**, who may also change things, and only after a phone approval. The gateway gives each role only
its tools:

| Keycloak group (`groups` claim) | Keycloak user | Tools                                                                                                                              |
|---------------------------------|---------------|------------------------------------------------------------------------------------------------------------------------------------|
| `netops-viewer`         | `netops-viewer-user` | `pyats_list_devices`, `pyats_run_show_command`, `pyats_show_running_config`, `pyats_show_logging`, `pyats_ping_from_network_device` |
| `netops-admin`          | `netops-admin-user`  | all of the above, plus the 17 write/execute tools (`pyats_configure_device`, `pyats_run_linux_command`, `pyats_run_dynamic_test`, `pyats_testbed_build`, …) |

Of the admin tools, 12 change a device or run code and additionally need a
**Duo push** to the logged-in admin each time they are called (the push
shows the tool, device and first lines of the command). Read-only tools, and
everything a viewer can do, never ask.

Both users' password is `DEMO_USER_PASSWORD` from `.env` (default `kong`). You sign in the way you would with any
corporate tool: Claude Code opens the Keycloak login page in your browser,
and whoever logs in there is who Claude Code acts as. No token gets a 401
that tells Claude Code where to log in; a valid token for a user in neither
group gets a 403. As a viewer, Claude Code doesn't even see the config
tools, so asking it to change the network simply isn't possible.

### Deployment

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

### How it's implemented

#### 1. Identity: Keycloak

[keycloak/setup.sh](keycloak/setup.sh) creates:

- the **`kong` realm**, which holds the users;
- the **groups `netops-admin` and `netops-viewer`**;
- a **`groups` client scope** that puts the user's groups in the access
  token, e.g. `"groups": ["netops-viewer"]`;
- the public **`claude-code`** client, which Claude Code signs in with:
  browser login, Authorization Code with PKCE, redirect to
  `http://localhost:33418/callback` only;
- short token and session lifetimes (5-minute access tokens), and **no
  client that allows the password grant**, so there is no way to get a token
  without the browser login. The optional `mcp-client` test client
  (`ENABLE_TEST_CLIENT=true`) is the only exception, for
  [keycloak/test-mcp-acl.sh](keycloak/test-mcp-acl.sh);
- the two users, `netops-viewer-user` and `netops-admin-user`.

Who may do what lives only in Keycloak. To give someone access, add them to
the `netops-admin` or `netops-viewer` group in the `kong` realm; to take it
away, remove them. Nothing changes in Kong; the user's next token carries
the new groups. See
[Sign in as yourself](docs/run-it-yourself.md#sign-in-as-yourself) and
[Change what a user may do](docs/run-it-yourself.md#change-what-a-user-may-do)
for the steps, and
[Demo: same person, two roles](docs/run-it-yourself.md#demo-same-person-two-roles)
for a walkthrough. In a company, Keycloak would
federate to the corporate IdP (the same SSO you log in to Claude with), so
the person behind Claude Code and the person Kong authorizes are the same
identity.

#### 2. Authentication and tool rules: Kong AI Gateway

[konnect/create-mcp-acl.sh](konnect/create-mcp-acl.sh) configures the AI
Gateway in Konnect. It's safe to re-run, and resets the access rules to the
ones below.

1. **MCP server `pyats-tools`**, created if missing: a passthrough listener
   on `/pyats-tools` forwarding to `http://pyats-mcp:8080/mcp`.
2. **Auth strategy `keycloak-kong`** (`openid-connect`): validates the bearer
   token against `http://keycloak:8080/realms/kong` and maps its `groups`
   claim to the AI Consumer Groups with those names
   (`consumer_groups_claim: [groups]`, `consumer_groups_optional: false`).
   No AI Consumer per user is needed: Konnect allows either `consumer_claims` or `consumer_groups_claim` on a strategy, and this one only maps groups. It also
   copies the token's `preferred_username` and `groups` into
   `X-Authenticated-User` / `X-Authenticated-Groups` headers on every request
   it forwards to pyATS (`upstream_headers_claims` /
   `upstream_headers_names`), so the MCP server and the logs know which user
   made each tool call. Kong replaces any such header the client sends with
   the value from the token, so it can't be faked.
3. **AI Consumer Groups `netops-admin` and `netops-viewer`**, named like the
   Keycloak groups.
4. **Access rules and OAuth discovery on `pyats-tools`**:
   ```yaml
   access:
     auth_strategies: [keycloak-kong]
     acl_attribute_type: consumer                                  # ACLs name AI Consumer Groups
     default_tool_acls: { allow: [netops-admin, netops-viewer] }   # tools without their own rule
     metadata:                                                     # OAuth Protected Resource Metadata (RFC 9728)
       resource: http://localhost:8010/pyats-tools
       endpoint: /.well-known/oauth-protected-resource/pyats-tools
       authorization_servers: [http://localhost:8080/realms/kong]
       scopes_supported: [openid]
   tools:                                                           # replace the default per tool
     - { name: pyats_configure_device,        access: { acls: { allow: [netops-admin] } } }
     - { name: pyats_run_linux_command,       access: { acls: { allow: [netops-admin] } } }
     - { name: pyats_run_dynamic_test,        access: { acls: { allow: [netops-admin] } } }
     # … 17 admin-only tools in total, see ADMIN_TOOLS in the script
   ```
   There is no server-level `acls` ("who may connect"): only tokens whose
   user is in one of the two groups get in anyway, because of
   `consumer_groups_optional: false`. With `metadata` set, Kong answers a
   request without a token with `401` and
   `WWW-Authenticate: Bearer resource_metadata=".../.well-known/oauth-protected-resource/pyats-tools"`,
   and serves that document. It names Keycloak as the authorization server,
   which is how an MCP client finds out where to send the user to log in.
   `authorization_servers` is set explicitly because the strategy's issuer
   (`keycloak:8080`) only resolves inside Docker.

To see it in the Konnect UI, go to **AI Gateway → ai_gateway_1**:

| Object | Where |
|---|---|
| Auth strategy | **Auth Strategies → Keycloak (kong realm)** |
| Consumer groups | **Consumer Groups** → `netops-admin`, `netops-viewer` |
| Access rules | **MCP servers → pyATS Tools** → **ACLs** (attribute type, **Default tool ACL**) and **Tools** |

`pyats-tools` is a passthrough listener, so Konnect never stores the pyATS
tool list: **Tools** shows only the four tools with their own rule, and every
other tool falls under the default tool ACL. Tool names aren't checked
against the server, so a typo silently leaves that tool open to viewers.

#### 3. Connecting Claude Code

Claude Code handles the login itself, the standard MCP authorization flow.
The `pyats` entry in [.mcp.json](.mcp.json) has no credentials, only the
Keycloak client to sign in with:

```json
"pyats": {
  "type": "http",
  "url": "http://localhost:8010/pyats-tools",
  "oauth": { "clientId": "claude-code", "callbackPort": 33418 }
}
```

On the first connect Kong answers 401 and points to its Protected Resource
Metadata. Claude Code follows it to Keycloak and opens the Keycloak login
page in your browser. After you sign in, Keycloak redirects to Claude Code's
local listener on port 33418 with an authorization code, which Claude Code
exchanges (with its PKCE verifier) for an access token and a refresh token.
Claude Code keeps them in its own credential store, refreshes the access
token by itself, and shows the server as authenticated in `/mcp`. No password
ever passes through Claude Code. To act as someone else, use **Clear
authentication** in `/mcp` and sign in again.

#### 4. Duo at login and on dangerous tools

Duo is used in two separate places:

- **At login (Keycloak).** [keycloak/setup-duo.sh](keycloak/setup-duo.sh) adds
  a Duo step ([keycloak/duo-authenticator](keycloak/duo-authenticator)) to the
  browser login: password, then the Duo prompt. On success the token carries
  `amr = [pwd, duo]`, and Kong's auth strategy refuses tokens without it, so a
  token minted any other way is useless. Details: [docs/duo.md](docs/duo.md).
- **On dangerous tools (cisco-guard).** Calls to the 12 tools listed in
  [guard/policy.yaml](guard/policy.yaml) block until the logged-in user
  approves a Duo push (45 s, then denied; fails closed). Details:
  [docs/guard.md](docs/guard.md#duo-approval).

> [!IMPORTANT]
> Duo MFA happens **at login**, and a push is required **only on the listed
> tools**. It is not MFA on every request: after login, read-only calls and
> the tool list never prompt, and the access token is renewed silently.

#### 5. AI Defense

Inside `cisco-guard`, [Cisco AI Defense](docs/ai-defense.md) inspects each
tool call's arguments before it runs and the result before the model sees it
(this is where instructions hidden in device output are caught). In `monitor`
mode it only logs; in `block` mode it stops the call. A blocked call never
reaches the Duo push. [ai-defense/scan-tools.sh](ai-defense/scan-tools.sh)
scans the MCP tool definitions and writes a report. Without an API key the
guard does not call AI Defense, and nothing leaves your network.

#### 6. Observability

[konnect/create-mcp-observability.sh](konnect/create-mcp-observability.sh)
attaches an `http-log` policy to `pyats-tools`, so the data plane sends a log
record for every MCP request to Vector. Vector turns each record into one
event per MCP call (who, role, tool, decision, request, reply) and stores it
in Splunk Cloud through the HTTP Event Collector, where a Splunk dashboard
shows it. `cisco-guard` also logs every Duo decision and AI Defense verdict,
which a second dashboard shows. See [the observability guide](docs/observability.md).

### Request flow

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

## What's in here

| Path | Purpose |
|---|---|
| [docker-compose.yml](docker-compose.yml) | `kong-ai-dp`, `keycloak` + `postgres`, `pyats-mcp`; `cisco-guard`; `vector` in the `observability` profile |
| [konnect/create-ai-gateway.sh](konnect/create-ai-gateway.sh) | Creates the AI Gateway in Konnect, the data plane certificate and the `AI_*` values in `.env` |
| [konnect/create-mcp-acl.sh](konnect/create-mcp-acl.sh) | Creates the `pyats-tools` MCP server, the `keycloak-kong` auth strategy, the two AI Consumer Groups, the access rules and the OAuth discovery metadata |
| [konnect/create-mcp-observability.sh](konnect/create-mcp-observability.sh) | Creates the `mcp-http-log` policy and attaches it to `pyats-tools` (`remove` undoes it) |
| [observability/](observability/) | Vector pipeline: Kong log records in, Splunk HEC events out |
| [splunk/](splunk/) | The MCP dashboard, and `setup.sh` (index, HEC token, dashboard) |
| [docs/run-it-yourself.md](docs/run-it-yourself.md) | Setup steps, ports, debugging, tear-down |
| [docs/observability.md](docs/observability.md) | How the Vector → Splunk Cloud pipeline works, with real log examples |
| [keycloak/setup.sh](keycloak/setup.sh) | Creates the `kong` realm, the two groups and the `groups` claim, the `claude-code` client (and `mcp-client` only on request), the token lifetimes and the two users |
| [keycloak/test-mcp-acl.sh](keycloak/test-mcp-acl.sh) | Checks the OAuth discovery and the rules through Kong as each user |
| [docs/guard.md](docs/guard.md) | `cisco-guard`: the hop between Kong and pyATS: the Duo push on dangerous tools, the token, logging |
| [docs/ai-defense.md](docs/ai-defense.md) | Cisco AI Defense: what is inspected, modes, failure behaviour, tool-definition scan, the injection demo |
| [ai-defense/](ai-defense) | `scan-tools.sh` and its reports |
| [splunk/cisco-guard.json](splunk/cisco-guard.json) | Dashboard for Duo decisions and AI Defense verdicts |
| [guard/policy.yaml](guard/policy.yaml) | Which tools need a Duo push |
| [guard/](guard) | Source of `cisco-guard` (Python) and [its tests](guard/tests/test-guard.sh) |
| [docs/duo.md](docs/duo.md) | Duo in the login (and how it differs from the push): how it works, set-up, tests, troubleshooting |
| [keycloak/duo-authenticator/](keycloak/duo-authenticator) | The Keycloak login step that sends the user to Duo (Java, on Duo's SDK) |
| [keycloak/setup-duo.sh](keycloak/setup-duo.sh) | Adds Duo to the Keycloak login flow and the `amr` claim |
| [duo/tests/](duo/tests) | Proves a password alone gets no token, and that Kong needs the Duo proof |
| [keycloak/test-hardening.sh](keycloak/test-hardening.sh) | Proves the ways around the login are closed: password grant, direct access to `pyats-mcp`, forged tokens, token lifetimes |
| [docker-compose.debug.yml](docker-compose.debug.yml) | Debugging only: publishes `pyats-mcp` on `localhost:8081`, bypassing Kong |
| [.mcp.json](.mcp.json), [.claude/settings.json](.claude/settings.json) | The `pyats` server for Claude Code (OAuth sign-in via Keycloak), pre-approved |

## Next steps

| Document | What's in it |
|---|---|
| [🚀 Run it yourself](docs/run-it-yourself.md) | Prerequisites, then step by step: create the AI Gateway, set up Keycloak, protect the MCP server, add the Cisco checks, use it from the CLI and Claude Code, and turn on observability |
| [🔐 Duo](docs/duo.md) | Multi-factor login: set-up of the Duo Web SDK application, the token proof Kong checks, tests, troubleshooting |
| [🧩 cisco-guard](docs/guard.md) | The Duo push on dangerous tools: the policy list, what the push shows, fail-closed behaviour, trust model |
| [🛡️ AI Defense](docs/ai-defense.md) | Inspecting tool arguments and results, monitor vs block, scanning tool definitions, the injection demo |
| [📊 Observability](docs/observability.md) | What Vector and Splunk Cloud each do, what an MCP event contains, the dashboards, SPL searches, and one real tool call followed from Kong's log record to a Splunk event |
