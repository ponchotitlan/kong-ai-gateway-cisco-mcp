<h1 align="center">.ılı.ılı. Cisco 🤝 Kong 🦍</h1>
<h2 align="center">Use Case: AI-assisted NetOps stack</h2>

<p align="center">
  <a href="https://konghq.com/products/kong-ai-gateway"><img alt="Kong AI Gateway" src="https://img.shields.io/badge/Kong_AI_Gateway-2.3.1-003459?style=flat&logo=kong&logoColor=white"></a>
  <a href="https://cloud.konghq.com"><img alt="Kong Konnect" src="https://img.shields.io/badge/Kong_Konnect-cloud-003459?style=flat&logo=kong&logoColor=white"></a>
  <a href="https://github.com/automateyournetwork/pyATS_MCP"><img alt="pyATS" src="https://img.shields.io/badge/Cisco_pyATS-MCP_server-049FD9?style=flat&logo=cisco&logoColor=white"></a>
  <a href="https://duo.com"><img alt="Cisco Duo" src="https://img.shields.io/badge/Cisco_Duo-MFA_%2B_push_approval-6BBE4B?style=flat&logo=cisco&logoColor=white"></a>
  <a href="https://www.cisco.com/site/us/en/products/security/ai-defense/index.html"><img alt="Cisco AI Defense" src="https://img.shields.io/badge/Cisco_AI_Defense-traffic_inspection-049FD9?style=flat&logo=cisco&logoColor=white"></a>
  <a href="docs/guard.md"><img alt="cisco-guard" src="https://img.shields.io/badge/cisco--guard-Python_3.12-3776AB?style=flat&logo=python&logoColor=white"></a>
  <a href="https://claude.com/claude-code"><img alt="Claude Code" src="https://img.shields.io/badge/Claude_Code-D97757?style=flat&logo=claude&logoColor=white"></a>
  <a href="https://www.splunk.com/en_us/products/splunk-cloud-platform.html"><img alt="Splunk Cloud" src="https://img.shields.io/badge/Splunk_Cloud-HEC-000000?style=flat&logo=splunk&logoColor=white"></a>
</p>

A proof of concept for running AI-driven network operations safely: Kong AI
Gateway sits between AI assistants and Cisco MCP servers and decides **who**
may use **which tools**, and records **what they did**. Kong stays the single
enforcement point and Cisco supplies the signals:

- **Cisco Duo** adds MFA at login (it decides which tools you see) and a push
  approval on dangerous tool calls such as device configuration, so a human
  confirms what actually runs.
- **Cisco AI Defense** inspects MCP requests and tool results (for example,
  injected instructions in device output) and scans tool definitions, in
  monitor or block mode.
- **cisco-guard**, a small service in front of the MCP server, runs the Duo push
  and the AI Defense checks, and redacts secrets (passwords, keys, SNMP
  communities) from results before the model sees them.
- Every decision is recorded in Splunk through Vector.

```mermaid
flowchart TB
    CC["🤖 Claude Code<br/><i>Anthropic</i>"]
    KG["🦍 Kong AI Gateway<br/><i>Kong</i>"]
    CG["🛂 cisco-guard<br/><i>Cisco</i>"]
    PY["🌐 pyATS MCP server<br/><i>Cisco</i>"]
    NET["🖧 Network devices"]

    CC -->|MCP| KG --> CG --> PY --> NET

    subgraph ID ["Identity"]
        direction TB
        KC["🔑 Keycloak<br/><i>Keycloak</i>"]
        DUO["📲 Duo<br/><i>Cisco</i>"]
        KC -. MFA .-> DUO
    end

    subgraph SEC ["Security and visibility"]
        direction TB
        AID["🛡️ AI Defense<br/><i>Cisco</i>"]
        SPL["📊 Splunk<br/><i>Cisco</i>"]
    end

    CC -. login .-> KC
    KG -. verifies token .-> KC
    CG -. push approval .-> DUO
    CG -. inspection .-> AID
    CG -. events .-> SPL
```

**📖 Overview** · [🏗️ Architecture](docs/architecture.md) · [🔧 Implementation](docs/implementation.md) · [🚀 Run it yourself](docs/run-it-yourself.md) · [🔐 Duo](docs/duo.md) · [🧩 cisco-guard](docs/guard.md) · [🛡️ AI Defense](docs/ai-defense.md) · [📊 Observability](docs/observability.md)

- [About this PoC](#about-this-poc)
- [General architecture](#general-architecture)
- [Use case: the pyATS MCP server](#use-case-the-pyats-mcp-server)
- [Quick start](#quick-start)
- [Documentation](#documentation)

## About this PoC

AI assistants such as Claude Code can now operate a network through **MCP
servers**. An MCP server exposes tools like "run a show command" or
"configure a device", and the model decides when to call them. That's
powerful, and it raises the questions every NetOps team asks about any
access to its devices. This PoC answers them with a set of foundations, all
enforced **in the gateway instead of in each MCP server**.

| Foundation | What it means here | How the PoC delivers it |
|---|---|---|
| 🔐 **Security** | Only verified people reach the tools, and what goes in and out of them is safe | Login is password **plus Cisco Duo**, and Kong refuses tokens without proof that Duo ran ([docs/duo.md](docs/duo.md)). **Cisco AI Defense** inspects tool arguments and results, so a hidden instruction in a device banner is flagged or stopped in `block` mode ([docs/ai-defense.md](docs/ai-defense.md)) |
| 🏛️ **Governance** | Each role does only what it is allowed to do, and a human approves the risky actions | Roles come from the identity provider, and each role sees and can call only its tools. Config-changing and code-running tools need a **Duo push** to the logged-in user first, and denied or unanswered calls never reach the network ([docs/guard.md](docs/guard.md)) |
| 🪪 **Identity** | Every request is tied to a real person | Every request carries a token from the corporate identity provider (Keycloak). The MCP server never handles credentials |
| 🙈 **Data protection** | Secrets never reach the model, the chat history or the AI provider | `cisco-guard` replaces passwords, keys and SNMP communities with `<redacted>` in every tool result ([docs/guard.md](docs/guard.md#secret-redaction)) |
| 📊 **Observability** | Every action can be traced after the fact | One record per tool call (when, who, which tool, arguments, reply, allowed or denied) plus every Duo and AI Defense decision, sent through Vector to Splunk dashboards ([docs/observability.md](docs/observability.md)) |
| 🛠️ **Operability** | Easy to run, change and extend | The whole stack starts with Docker Compose and setup scripts. Policy lives in config files such as `guard/policy.yaml`, with `monitor` and `block` modes to roll controls out gradually, and tests that need no phone or tenant |
| 🔌 **Extensibility** | Adding another MCP server does not mean starting over | The MCP servers stay unchanged. A new one reuses the same login, the same kind of rules and the same dashboards |

Two Cisco services supply signals that Kong does not produce itself, and Kong
stays the single entry point that enforces them: **Duo** (login and approval)
and **AI Defense** (content inspection). Duo MFA happens **once, at login**, and a
push is required **only on the listed dangerous tools**, one per call. It is
not MFA on every request.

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

Every request is authenticated, authorized per tool, checked by Cisco AI
Defense and, on dangerous tools, approved by the user with a Duo push, and
every decision is logged. The control plane (Kong Konnect) only holds the
configuration. MCP traffic and its logs never pass through it. The
step-by-step description, the building blocks and the full request flow are
in [docs/architecture.md](docs/architecture.md).

## Use case: the pyATS MCP server

[Cisco pyATS](https://developer.cisco.com/pyats/) is Cisco's network test
and automation framework. The
[pyATS MCP server](https://github.com/automateyournetwork/pyATS_MCP) turns it into
MCP tools, from read-only ones like `show` commands to ones that change
the network, like pushing configuration.

A NetOps team has two kinds of people. **Viewers** troubleshoot and see only
the read-only tools. **Admins** may also change things, and the 12 tools that
change a device or run code ask for a **Duo push** each time.

| Keycloak group | Demo user | Sees |
|---|---|---|
| `netops-viewer` | `netops-viewer-user` | 5 read-only tools |
| `netops-admin` | `netops-admin-user` | all tools, 12 of them behind a Duo push |

Both users' password is `DEMO_USER_PASSWORD` from `.env` (default `kong`).
Claude Code opens the Keycloak login page in your browser, and whoever logs in
there is who Claude Code acts as. As a viewer, Claude Code doesn't even see
the config tools.

## Quick start

1. Follow [Run it yourself](docs/run-it-yourself.md): prerequisites, then
   create the AI Gateway, set up Keycloak, protect the MCP server and add
   the Cisco checks.
2. Start Claude Code in this folder and run `/mcp` to sign in to `pyats`.
3. Ask it to list the devices, then to change one, and watch the Duo push.

## Documentation

| Document | What's in it |
|---|---|
| [🏗️ Architecture](docs/architecture.md) | The request steps, the building blocks, the deployment diagram and the full request flow |
| [🔧 Implementation](docs/implementation.md) | How Keycloak, the Kong AI Gateway rules and the Claude Code connection are configured |
| [🚀 Run it yourself](docs/run-it-yourself.md) | Prerequisites, then step by step: create the AI Gateway, set up Keycloak, protect the MCP server, add the Cisco checks, use it from the CLI and Claude Code, and turn on observability |
| [🔐 Duo](docs/duo.md) | Multi-factor login: set-up of the Duo Web SDK application, the token proof Kong checks, tests, troubleshooting |
| [🧩 cisco-guard](docs/guard.md) | The Duo push on dangerous tools: the policy list, what the push shows, fail-closed behaviour, trust model |
| [🛡️ AI Defense](docs/ai-defense.md) | Inspecting tool arguments and results, monitor vs block, scanning tool definitions, the injection demo |
| [📊 Observability](docs/observability.md) | What Vector and Splunk Cloud each do, what an MCP event contains, the dashboards, SPL searches and a real tool call followed into Splunk |

---

<div align="center"><br />
    Made with ☕️ by Poncho Sandoval - <code>Developer Advocate 🥑 @ DevNet - Cisco Systems 🇵🇹</code>
</div>