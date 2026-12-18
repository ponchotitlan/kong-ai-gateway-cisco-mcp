# Implementation

[📖 Overview](../README.md) · [🏗️ Architecture](architecture.md) · **🔧 Implementation** · [🚀 Run it yourself](run-it-yourself.md) · [🔐 Duo](duo.md) · [🧩 cisco-guard](guard.md) · [🛡️ AI Defense](ai-defense.md) · [📊 Observability](observability.md)

How the identity, gateway and client pieces are configured. For the Duo
login and push, see [Duo](duo.md) and [cisco-guard](guard.md). For AI
Defense, see [AI Defense](ai-defense.md). For logging, see
[Observability](observability.md).

## 1. Identity: Keycloak

[keycloak/setup.sh](../keycloak/setup.sh) creates:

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
  [keycloak/test-mcp-acl.sh](../keycloak/test-mcp-acl.sh);
- the two users, `netops-viewer-user` and `netops-admin-user`.

Who may do what lives only in Keycloak. To give someone access, add them to
the `netops-admin` or `netops-viewer` group in the `kong` realm; to take it
away, remove them. Nothing changes in Kong; the user's next token carries
the new groups. See
[Sign in as yourself](run-it-yourself.md#sign-in-as-yourself) and
[Change what a user may do](run-it-yourself.md#change-what-a-user-may-do)
for the steps, and
[Demo: same person, two roles](run-it-yourself.md#demo-same-person-two-roles)
for a walkthrough. In a company, Keycloak would
federate to the corporate IdP (the same SSO you log in to Claude with), so
the person behind Claude Code and the person Kong authorizes are the same
identity.

## 2. Authentication and tool rules: Kong AI Gateway

[konnect/create-mcp-acl.sh](../konnect/create-mcp-acl.sh) configures the AI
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

## 3. Connecting Claude Code

Claude Code handles the login itself, the standard MCP authorization flow.
The `pyats` entry in [.mcp.json](../.mcp.json) has no credentials, only the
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

[📖 Overview](../README.md) · [🏗️ Architecture](architecture.md) · **🔧 Implementation** · [🚀 Run it yourself](run-it-yourself.md) · [🔐 Duo](duo.md) · [🧩 cisco-guard](guard.md) · [🛡️ AI Defense](ai-defense.md) · [📊 Observability](observability.md)
