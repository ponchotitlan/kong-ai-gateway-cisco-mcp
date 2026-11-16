# NetOps with Kong AI Gateway and Cisco MCP servers

[![Kong AI Gateway](https://img.shields.io/badge/Kong_AI_Gateway-2.3.1-003459?style=flat&logo=kong&logoColor=white)](https://konghq.com/products/kong-ai-gateway)
[![Kong Konnect](https://img.shields.io/badge/Kong_Konnect-cloud-003459?style=flat&logo=kong&logoColor=white)](https://cloud.konghq.com)
[![Keycloak](https://img.shields.io/badge/Keycloak-26.4.5-4D4D4D?style=flat&logo=keycloak&logoColor=white)](https://www.keycloak.org)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-17-4169E1?style=flat&logo=postgresql&logoColor=white)](https://www.postgresql.org)
[![Docker Compose](https://img.shields.io/badge/Docker_Compose-2496ED?style=flat&logo=docker&logoColor=white)](https://docs.docker.com/compose/)
[![MCP](https://img.shields.io/badge/MCP-Model_Context_Protocol-000000?style=flat&logo=modelcontextprotocol&logoColor=white)](https://modelcontextprotocol.io)
[![pyATS](https://img.shields.io/badge/Cisco_pyATS-MCP_server-049FD9?style=flat&logo=cisco&logoColor=white)](https://github.com/ponchotitlan/pyATS_MCP)
[![Claude Code](https://img.shields.io/badge/Claude_Code-D97757?style=flat&logo=claude&logoColor=white)](https://claude.com/claude-code)
[![OpenID Connect](https://img.shields.io/badge/OpenID_Connect-F78C40?style=flat&logo=openid&logoColor=white)](https://openid.net/connect/)
[![Vector](https://img.shields.io/badge/Vector-0.49.0-6E46DC?style=flat&logo=datadog&logoColor=white)](https://vector.dev)
[![Splunk Cloud](https://img.shields.io/badge/Splunk_Cloud-HEC-000000?style=flat&logo=splunk&logoColor=white)](https://www.splunk.com/en_us/products/splunk-cloud-platform.html)
[![Bash](https://img.shields.io/badge/Bash-4EAA25?style=flat&logo=gnubash&logoColor=white)](https://www.gnu.org/software/bash/)

A proof of concept for running AI-driven network operations safely: Kong AI
Gateway sits between AI assistants and Cisco MCP servers and decides **who**
may use **which tools**, and records **what they did**. The first use case
is the [pyATS MCP server](https://github.com/ponchotitlan/pyATS_MCP).

**📖 Overview** · [🚀 Run it yourself](docs/run-it-yourself.md) · [📊 Observability](docs/observability.md)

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
| **What may they do?** | Every client sees every tool, including config changes | Each role sees and can call only its tools; the rest are blocked before they reach the server |
| **What happened?** | Scattered, per-server logs, if any | One record per tool call: when, who, which tool, arguments, reply, allowed or denied |

The goal of this PoC is to show that these controls can live **in the
gateway, not in each MCP server**. The MCP servers stay unchanged, users and
roles stay in the identity provider, and adding another MCP server means
reusing the same login, the same kind of rules and the same dashboards.

## General architecture

```mermaid
flowchart LR
    clients["🤖 <b>AI clients</b><br/>Claude Code · agents · CLI"]
    idp["🔑 <b>Identity provider</b><br/>Keycloak<br/><i>users and roles</i>"]

    subgraph gw["Kong AI Gateway"]
        direction TB
        cp["☁️ <b>Control plane</b><br/>Kong Konnect<br/><i>configuration</i>"]
        dp["🛡️ <b>Data plane</b><br/>authenticate → authorize tool → log"]
        cp -- "config push" --> dp
    end

    subgraph servers["Cisco MCP servers"]
        direction TB
        pyats["pyATS MCP"]
        more["more MCP servers<br/><i>future use cases</i>"]
    end

    net["🌐 <b>Network</b><br/>devices and platforms"]
    obs["📊 <b>Observability</b><br/>Vector · Splunk Cloud"]

    clients -. "① log in" .-> idp
    clients -- "② MCP request + token" --> dp
    dp -. "verify token" .-> idp
    dp -- "③ allowed calls only" --> servers
    servers --> net
    dp -- "④ one record per call" --> obs
```

Every MCP request goes through the same four steps:

1. **Log in.** The gateway tells the AI client where to log in, and the
   client opens the identity provider's login page in the user's browser.
   The user signs in there, and the client gets a token that names them and
   carries their groups.
2. **Authenticate.** The gateway's data plane checks the token on every
   request. No valid token, no access.
3. **Authorize per tool.** The gateway maps the role to a set of allowed
   tools. It hides the other tools from the tool list and blocks calls to
   them, so they never reach the MCP server.
4. **Observe.** The gateway logs every call (who, tool, decision, request
   and reply) to the observability stack.

| Building block | Role | In this PoC |
|---|---|---|
| Identity provider | Owns users and roles, issues tokens | Keycloak (OpenID Connect) |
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
[pyATS MCP server](https://github.com/ponchotitlan/pyATS_MCP) turns it into
nine MCP tools, from read-only ones like `show` commands to ones that change
the network, like pushing configuration.

A NetOps team has two kinds of people: **viewers**, who troubleshoot, and
**admins**, who may also change things. The gateway gives each role only
its tools:

| Keycloak group (`groups` claim) | Keycloak user | Tools                                                                                                                              |
|---------------------------------|---------------|------------------------------------------------------------------------------------------------------------------------------------|
| `netops-viewer`         | `netops-viewer-user` | `pyats_list_devices`, `pyats_run_show_command`, `pyats_show_running_config`, `pyats_show_logging`, `pyats_ping_from_network_device` |
| `netops-admin`          | `netops-admin-user`  | all of the above, plus `pyats_configure_device`, `pyats_run_linux_command`, `pyats_run_dynamic_test`, `pyats_load_external_inventory` |

Both users' password is `kong`. You sign in the way you would with any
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
        kc["keycloak<br/>realm: kong<br/>:8080"]
        pg[("postgres")]
        mcp["pyats-mcp<br/>:8000/mcp<br/>(not published)"]
    end

    devices["Network devices<br/>R1 · R2 · SW1 · SW2"]

    cc -- "Bearer JWT" --> dp
    cli -- "Bearer JWT" --> dp
    cc -. "browser login (code + PKCE)" .-> kc
    cli -. "get token" .-> kc
    cp -- "config push (mTLS)" --> dp
    dp -- "discovery + JWKS" --> kc
    kc --- pg
    dp -- "allowed MCP calls" --> mcp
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
- **`pyats-mcp`** isn't published on the host, so it can't be called
  without going through Kong.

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
- the public **`mcp-client`** client (password grant), used only by the
  scripted check [keycloak/test-mcp-acl.sh](keycloak/test-mcp-acl.sh);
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
   on `/pyats-tools` forwarding to `http://pyats-mcp:8000/mcp`.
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
     - { name: pyats_load_external_inventory, access: { acls: { allow: [netops-admin] } } }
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

#### 4. Observability

[konnect/create-mcp-observability.sh](konnect/create-mcp-observability.sh)
attaches an `http-log` policy to `pyats-tools`, so the data plane sends a log
record for every MCP request to Vector. Vector turns each record into one
event per MCP call (who, role, tool, decision, request, reply) and stores it
in Splunk Cloud through the HTTP Event Collector, where a Splunk dashboard
shows it. See [the observability guide](docs/observability.md).

### Request flow

```mermaid
sequenceDiagram
    autonumber
    actor U as User
    participant C as Claude Code / curl
    participant K as Keycloak (realm kong)
    participant G as kong-ai-dp (AI Gateway)
    participant P as pyats-mcp

    C->>G: MCP initialize (no token yet)
    G-->>C: 401 + WWW-Authenticate: resource_metadata=…/.well-known/oauth-protected-resource/pyats-tools
    C->>G: GET Protected Resource Metadata
    G-->>C: authorization_servers: [http://localhost:8080/realms/kong]
    C->>K: authorization server metadata (/.well-known/…)
    C->>U: open browser on the Keycloak login page (client claude-code, PKCE)
    U->>K: username + password
    K-->>C: redirect to localhost:33418/callback with code
    C->>K: code + PKCE verifier
    K-->>C: access token + refresh token (claim groups)

    C->>G: MCP request with header "Authorization: Bearer access-token"
    G->>K: discovery + signing keys (JWKS, cached)
    G->>G: verify signature, issuer, expiry
    alt token missing or invalid
        G-->>C: 401 Unauthorized
    end
    G->>G: groups claim → AI Consumer Groups (netops-admin / netops-viewer)
    alt user in neither group
        G-->>C: 403 Forbidden
    end

    C->>G: tools/list
    G->>P: tools/list
    P-->>G: all 9 tools
    G-->>C: only the tools these groups may use

    C->>G: tools/call pyats_configure_device
    alt user is in netops-admin
        G->>P: tools/call
        P-->>G: result
        G-->>C: result
    else user is only in netops-viewer
        G-->>C: 403 Forbidden (never reaches pyATS)
    end
```

Every allow/deny decision is written to the AI Gateway's audit log.

## What's in here

| Path | Purpose |
|---|---|
| [docker-compose.yml](docker-compose.yml) | `kong-ai-dp`, `keycloak` + `postgres`, `pyats-mcp`; `vector` in the `observability` profile |
| [konnect/create-ai-gateway.sh](konnect/create-ai-gateway.sh) | Creates the AI Gateway in Konnect, the data plane certificate and the `AI_*` values in `.env` |
| [konnect/create-mcp-acl.sh](konnect/create-mcp-acl.sh) | Creates the `pyats-tools` MCP server, the `keycloak-kong` auth strategy, the two AI Consumer Groups, the access rules and the OAuth discovery metadata |
| [konnect/create-mcp-observability.sh](konnect/create-mcp-observability.sh) | Creates the `mcp-http-log` policy and attaches it to `pyats-tools` (`remove` undoes it) |
| [observability/](observability/) | Vector pipeline: Kong log records in, Splunk HEC events out |
| [splunk/](splunk/) | The MCP dashboard, and `setup.sh` (index, HEC token, dashboard) |
| [docs/run-it-yourself.md](docs/run-it-yourself.md) | Setup steps, ports, debugging, tear-down |
| [docs/observability.md](docs/observability.md) | How the Vector → Splunk Cloud pipeline works, with real log examples |
| [keycloak/setup.sh](keycloak/setup.sh) | Creates the `kong` realm, the two groups and the `groups` claim, the `claude-code` and `mcp-client` clients, and the two users |
| [keycloak/test-mcp-acl.sh](keycloak/test-mcp-acl.sh) | Checks the OAuth discovery and the rules through Kong as each user |
| [.mcp.json](.mcp.json), [.claude/settings.json](.claude/settings.json) | The `pyats` server for Claude Code (OAuth sign-in via Keycloak), pre-approved |

## Next steps

| Document | What's in it |
|---|---|
| [🚀 Run it yourself](docs/run-it-yourself.md) | Prerequisites, then step by step: create the AI Gateway, set up Keycloak, protect the MCP server, use it from the CLI and Claude Code, and turn on observability. Also ports, debugging and tear-down. |
| [📊 Observability](docs/observability.md) | What Vector and Splunk Cloud each do, what an MCP event contains, the dashboard, SPL searches, and one real tool call followed from Kong's log record to a Splunk search. |
