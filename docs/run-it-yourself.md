# Run it yourself

[📖 Overview](../README.md) · [🏗️ Architecture](architecture.md) · [🔧 Implementation](implementation.md) · **🚀 Run it yourself** · [🔐 Duo](duo.md) · [🧩 cisco-guard](guard.md) · [🛡️ AI Defense](ai-defense.md) · [📊 Observability](observability.md)

Set up the PoC described in the [overview](../README.md) on your laptop:
Kong AI Gateway in front of the pyATS MCP server, users in Keycloak, and
optionally the observability stack. Run every command from the repository
root.

- [Prerequisites](#prerequisites)
- [Step 1: Create the AI Gateway](#step-1-create-the-ai-gateway)
- [Step 2: Set up the Keycloak users](#step-2-set-up-the-keycloak-users)
- [Step 3: Protect the MCP server](#step-3-protect-the-mcp-server)
- [Step 3b: Add the Cisco checks (Duo push, AI Defense)](#step-3b-add-the-cisco-checks-duo-push-ai-defense)
- [Step 4a: Use it from the CLI](#step-4a-use-it-from-the-cli)
- [Step 4b: Use it from Claude Code](#step-4b-use-it-from-claude-code)
  - [Sign in as yourself](#sign-in-as-yourself)
  - [Change what a user may do](#change-what-a-user-may-do)
  - [Demo: same person, two roles](#demo-same-person-two-roles)
- [Step 5 (optional): Observe MCP tool use in Splunk Cloud](#step-5-optional-observe-mcp-tool-use-in-splunk-cloud)
- [Ports](#ports)
- [Debugging pyats-mcp directly](#debugging-pyats-mcp-directly)
- [Undo / tear down](#undo--tear-down)

## Prerequisites

- Docker, `jq` and `curl`
- A Konnect account and a [Personal Access Token](https://cloud.konghq.com/global/account/tokens)
- The `pyats-mcp` image, which `docker compose up` builds from the upstream
  [pyATS_MCP](https://github.com/automateyournetwork/pyATS_MCP) repository.
  It mounts `../pyATS_MCP/testbed.yaml` and reads device credentials from
  `../pyATS_MCP/.env` (`PYATS_ENV_FILE`); set
  `PYATS_TESTBED_FILE` to use a different testbed.
- `cisco-ca.pem` in this directory: the corporate root CA that `kong-ai-dp`
  trusts for outbound HTTPS. It's git-ignored, so copy it in yourself. Off
  the corporate network, any valid PEM certificate will do.

## Step 1: Create the AI Gateway

1. Put your token in `.env` (see [.env.example](../.env.example)):
   ```bash
   cp .env.example .env
   # edit .env: PAT=kpat_...
   ```
2. Create the AI Gateway and the data plane certificate:
   ```bash
   ./konnect/create-ai-gateway.sh
   ```
   `KONNECT_REGION` defaults to `eu`; set `us`, `au`, `in` or `me` to match
   the subdomain of your Konnect UI (`KONNECT_REGION=us ./konnect/create-ai-gateway.sh`).
   The script creates `ai-gateway-1` (or reuses it), generates
   `certs/kong-ai/tls.crt` / `tls.key`, registers the certificate, and writes
   `AI_GATEWAY_ID` and the `AI_KONNECT_*` endpoints into `.env`.

> [!NOTE]
> **🖥️ See it in Konnect:** https://cloud.konghq.com → **AI Gateway** → **ai_gateway_1**
>
> The new AI Gateway. It's an AI Gateway resource of its own, so it doesn't
> appear among Gateway Manager's control planes.
>
> **Manually:** **AI Gateway → New AI Gateway** runs the same setup as a
> wizard. Copy the certificate it generates into `certs/kong-ai/`, and its
> ID and endpoints into the `AI_*` values in `.env`.

![Kong AI Gateway](images/konnect-ai-gateway.png)

3. Start the containers:
   ```bash
   docker compose up -d
   ```
   If you previously `source`d `.env` in the same shell, `unset` the
   `AI_KONNECT_*` variables first: exported values win over `.env`, and the
   data plane would connect to the old cluster.
4. Check that the data plane registered:
   ```bash
   set -a; . ./.env; set +a
   curl -s https://eu.api.konghq.com/v1/ai-gateways/$AI_GATEWAY_ID/nodes \
     -H "Authorization: Bearer $PAT" | jq '.data[] | {hostname, version}'
   ```

> [!NOTE]
> **🖥️ See it in Konnect:** https://cloud.konghq.com → **AI Gateway** → **ai_gateway_1** → **Data Plane Nodes**
>
> The `kong-ai-dp` container listed as a connected node, running version
> `2.3.1` (2.3 or later is needed for the OAuth discovery Claude Code uses to find Keycloak).
>
> **Manually:** not applicable. A node shows up when a data plane connects
> with a registered certificate; stopping the container marks it as
> disconnected.

![Kong Data Plane](images/konnect-dataplane.png)

## Step 2: Set up the Keycloak users

1. Wait for Keycloak to answer on `http://localhost:8080`, then:
   ```bash
   ./keycloak/setup.sh
   ```
   This creates the `kong` realm, the `netops-admin` and `netops-viewer`
   groups, a `groups` client scope that puts the user's groups in the access
   token, the `claude-code` client Claude Code signs in with, the
   two users, and the token lifetimes. It's safe to re-run, and it upgrades a
   realm set up by an earlier version of the script.

   Before the first `docker compose up`, set `KEYCLOAK_ADMIN_PASSWORD` and
   `DEMO_USER_PASSWORD` in `.env` (see [.env.example](../.env.example)); the
   script warns if they are still the defaults `admin` and `kong`. The
   admin password is only read when Keycloak starts on an empty database.

   The script also **closes the ways around the browser login**: no client
   in the realm allows the password grant (a token from just a username and
   password, with no browser and no MFA), including Keycloak's built-in
   `admin-cli`. Check it with `./keycloak/test-hardening.sh`.

> [!NOTE]
> **🖥️ See it in Keycloak:** http://localhost:8080 (`admin` / your `KEYCLOAK_ADMIN_PASSWORD`) → realm dropdown **kong** → **Realm settings**
>
> **General**: the `kong` realm, enabled. **Tokens**: **Access Token
> Lifespan** is 5 minutes. **Sessions**: **SSO Session Idle** 30 minutes and
> **SSO Session Max** 10 hours. Claude Code renews the short token by itself,
> so a removed user or group takes effect within minutes, and everyone signs
> in again at least once per working day (or after 30 idle minutes).
>
> **Manually:** use the realm dropdown → **Create realm** and name it `kong`,
> then set those values in **Tokens** and **Sessions**.

> [!NOTE]
> **🖥️ See it in Keycloak:** http://localhost:8080 → realm **kong** → **Client scopes** → **groups**
>
> A client scope with one *Group Membership* mapper: token claim name
> `groups`, **Full group path** off, only **Add to access token** and
> **Add to token introspection** on. Tokens then carry e.g.
> `"groups": ["netops-viewer"]`.
>
> **Manually:** **Create client scope** named `groups`, then **Mappers → By
> configuration → Group Membership** with those settings. Add the scope as a
> *Default* scope to both clients below (**Clients → … → Client scopes → Add
> client scope**). To check the result, use **Clients → claude-code → Client
> scopes → Evaluate**, pick a user and open **Generated access token**.

> [!NOTE]
> **🖥️ See it in Keycloak:** http://localhost:8080 → realm **kong** → **Clients** → **claude-code**
>
> **Settings**: **Client authentication** *Off* (a public client: Claude
> Code can't keep a secret); under **Authentication flow**, only **Standard
> flow** on; **Valid redirect URIs** exactly `http://localhost:33418/callback`
> (the `callbackPort` in [.mcp.json](../.mcp.json)). **Advanced → Proof Key
> for Code Exchange Code Challenge Method**: `S256`, so a stolen code is
> useless without Claude Code's verifier.
>
> **Manually:** **Create client** with client ID `claude-code` and those
> settings.

> [!NOTE]
> **🖥️ See it in Keycloak:** http://localhost:8080 → realm **kong** → **Clients** → **mcp-client**
>
> **Not there by default.** A public client with only **Direct access
> grants** on: it trades a username and password for a token without a
> browser, so it is a way around the login (and, later, around MFA). It is
> created only if you run `ENABLE_TEST_CLIENT=true ./keycloak/setup.sh`, for
> [keycloak/test-mcp-acl.sh](../keycloak/test-mcp-acl.sh) and the CLI
> examples in Step 4a. Run `./keycloak/setup.sh` again without it to remove
> the client. Claude Code never uses it.

![Keycloak client](images/keycloak-client.png)

> [!NOTE]
> **🖥️ See it in Keycloak:** http://localhost:8080 → realm **kong** → **Groups**, and **Users** → **netops-viewer-user** / **netops-admin-user** → **Groups**
>
> The groups `netops-viewer` and `netops-admin`; each user is a member of
> one. Group membership is what picks the user's tools in Kong. Users have
> a verified `@example.com` email and a non-temporary password.
>
> **Manually:** **Add user**, set a password with **Temporary** off on
> **Credentials**, and **Join group** on **Groups**. Nothing changes in
> Kong.

![Keycloak users](images/keycloak-users.png)

2. Check the users and their groups:
   - **Admin console:** open http://localhost:8080, log in as `admin` with
     your `KEYCLOAK_ADMIN_PASSWORD` (default `admin`), switch the realm dropdown from **master** to **kong**, then
     **Groups → netops-… → Members**.
   - **CLI:**
     ```bash
     ADMIN=$(curl -s http://localhost:8080/realms/master/protocol/openid-connect/token \
       -d client_id=admin-cli -d username=admin -d "password=${KEYCLOAK_ADMIN_PASSWORD:-admin}" -d grant_type=password | jq -r .access_token)
     for g in $(curl -s "http://localhost:8080/admin/realms/kong/groups" -H "Authorization: Bearer $ADMIN" | jq -r '.[] | "\(.id):\(.name)"'); do
       curl -s "http://localhost:8080/admin/realms/kong/groups/${g%%:*}/members" -H "Authorization: Bearer $ADMIN" \
         | jq -r --arg g "${g#*:}" '.[] | [.username, $g] | @tsv'
     done
     ```

**Add Duo to the login (optional but recommended).** With the `DUO_*` values
in `.env`, `./keycloak/setup.sh` also makes every browser login password +
Duo, and `./konnect/create-mcp-acl.sh` (Step 3) makes Kong require the proof.
The Keycloak image then needs the Duo step: `docker compose build keycloak`.
Everything is in [docs/duo.md](duo.md).

To give someone access, create them in the **kong** realm and add them to
`netops-admin` or `netops-viewer`. To take it away, remove them from the
group: their next token no longer carries it. Nothing changes in Kong.

## Step 3: Protect the MCP server

```bash
./konnect/create-mcp-acl.sh
```

This creates the MCP server, the Keycloak auth strategy, the two AI
Consumer Groups, the tool rules and the OAuth discovery metadata described
in
[Authentication and tool rules](implementation.md#2-authentication-and-tool-rules-kong-ai-gateway).
It's safe to re-run, but it resets the auth strategy and the access rules
to the ones in the script, overwriting changes made in the UI.

If you set this up with the earlier `mcp_role` version, the AI Consumers
`netops-admin` and `netops-viewer` are left behind but no longer used
(tokens now match AI Consumer Groups). Delete them in **Consumers** if you
like.

> [!NOTE]
> **🖥️ See it in Konnect:** https://cloud.konghq.com → **AI Gateway** → **ai_gateway_1** → **MCP servers** → **pyATS Tools**
>
> The `pyats-tools` MCP server: a passthrough listener on `/pyats-tools`
> forwarding to `http://pyats-mcp:8080/mcp`, with audit and payload logging
> on.
>
> **Manually:** add an MCP server of type passthrough listener with that
> path and upstream URL, and turn on audit and payload logging.

![Kong MCP Server](images/konnect-mcp-server.png)

> [!NOTE]
> **🖥️ See it in Konnect:** https://cloud.konghq.com → **AI Gateway** → **ai_gateway_1** → **Auth Strategies** → **Keycloak (kong realm)**
>
> The OpenID Connect strategy: issuer `http://keycloak:8080/realms/kong`,
> bearer auth, the `groups` claim mapped to AI Consumer Groups (required),
> no AI Consumer required, and `preferred_username` / `groups` forwarded
> upstream as `X-Authenticated-User` / `X-Authenticated-Groups`.
>
> **Manually:** add an OpenID Connect auth strategy with those values. The
> UI form may not show every field (`consumer_groups_claim`,
> `upstream_headers_claims`, `upstream_headers_names`); if it doesn't, set
> them with the script or the API.

![Kong Auth Strategy 1](images/konnect-auth-strategy-1.png)
![Kong Auth Strategy 2](images/konnect-auth-strategy-2.png)

> [!NOTE]
> **🖥️ See it in Konnect:** https://cloud.konghq.com → **AI Gateway** → **ai_gateway_1** → **Consumer Groups**
>
> The two AI Consumer Groups, `netops-admin` and `netops-viewer`, one per
> Keycloak group. There are no per-user consumers: users live only in
> Keycloak.
>
> **Manually:** add an AI Consumer Group per Keycloak group. Its name must
> match the Keycloak group name exactly.

> [!NOTE]
> **🖥️ See it in Konnect:** https://cloud.konghq.com → **AI Gateway** → **ai_gateway_1** → **MCP servers** → **pyATS Tools** → **ACLs** and **Tools**
>
> **ACLs**: auth strategy `keycloak-kong`, attribute type *consumer*, the
> **Default tool ACL** allowing both groups, and the **Protected Resource
> Metadata**: resource `http://localhost:8010/pyats-tools`, endpoint
> `/.well-known/oauth-protected-resource/pyats-tools`, authorization server
> `http://localhost:8080/realms/kong`, scope `openid`.
> **Tools**: only the four admin-only tools, each allowing `netops-admin`.
> The other five tools aren't listed: they fall under the default tool ACL.
>
> **Manually:** set the same ACLs and metadata, and add each admin-only tool
> with its own rule. Konnect doesn't check tool names against the server,
> so a typo silently leaves that tool open to viewers.

![Kong MCP Tools](images/konnect-mcp-tools.png)
![Kong MCP Tools 2](images/konnect-mcp-tools-2.png)

Then check all the cases at once. This script gets its tokens with the
password grant, so create the test client for the run and remove it after:

```bash
ENABLE_TEST_CLIENT=true ./keycloak/setup.sh
./keycloak/test-mcp-acl.sh
./keycloak/setup.sh            # removes mcp-client again
./keycloak/test-hardening.sh   # proves no way around the login is left open
```

Expected: no token → 401 with a `WWW-Authenticate` header whose
Protected Resource Metadata names `http://localhost:8080/realms/kong`; the
viewer sees 17 tools and gets 403 on `pyats_configure_device`; the admin sees
all 34. (`./konnect/create-mcp-acl.sh` also points the MCP server at
`cisco-guard`, which forwards to pyATS: [docs/guard.md](guard.md).)

## Step 3b: Add the Cisco checks (Duo push, AI Defense)

`cisco-guard` sits between Kong and pyATS and is already in the path after
Step 3. It adds two Cisco checks, each switched on by its own `.env` values,
and secret redaction, which is on by default. None is required for the PoC to work.

| Check | What it does | `.env` | Docs |
|---|---|---|---|
| **Duo push** | The logged-in user approves each call to one of the 12 dangerous tools on their phone. Deny, no answer or Duo down: the call does not run | `DUO_AUTH_IKEY`, `DUO_AUTH_SKEY`, `DUO_AUTH_API_HOST` (Duo **Auth API** app). `GUARD_DUO_MODE=mock` for a demo without a phone | [guard.md](guard.md#duo-approval) |
| **Secret redaction** | Replaces passwords, keys and SNMP communities in every tool result (for example `show running-config`) with `<redacted>` before the model sees them. Pattern matching: unknown formats are not removed | on by default; `GUARD_REDACT=false` turns it off | [guard.md](guard.md#secret-redaction) |
| **AI Defense** | Inspects tool arguments and results for attacks such as prompt injection | `AI_DEFENSE_API_KEY`, `AI_DEFENSE_REGION`, `AI_DEFENSE_MODE` (`monitor` by default, `block` to stop) | [ai-defense.md](ai-defense.md) |

```bash
docker compose build cisco-guard
docker compose up -d --force-recreate cisco-guard
./guard/tests/run-unit-tests.sh      # no phone, no tenant needed
./guard/tests/test-approval.sh       # mock Duo
./guard/tests/test-redaction.sh      # secrets removed from results, no device needed
./guard/tests/test-ai-defense.sh     # mock AI Defense
./ai-defense/scan-tools.sh           # scan the tool definitions (needs a key)
```

Remember the difference: **Duo MFA happens at login** (Step 2), and **a push
is required only on the listed tools**. It is not MFA on every request.
Read-only tools never ask.

## Step 4a: Use it from the CLI

Every request needs `Authorization: Bearer <access token>`. MCP over HTTP is
a session: `initialize`, then `notifications/initialized`, then any number of
requests carrying the `Mcp-Session-Id` header the server returned.

1. Get a token for a user. This uses the password grant on `mcp-client`,
   a shortcut for scripts that only exists after
   `ENABLE_TEST_CLIENT=true ./keycloak/setup.sh`:
   ```bash
   TOKEN=$(curl -s http://localhost:8080/realms/kong/protocol/openid-connect/token \
     -d client_id=mcp-client -d grant_type=password \
     -d username=netops-viewer-user --data-urlencode "password=$DEMO_USER_PASSWORD" | jq -r .access_token)
   ```
   Claude Code gets the same kind of token through the browser login (4b),
   which is the only way once the test client is removed.
2. Open an MCP session through Kong:
   ```bash
   MCP=http://localhost:8010/pyats-tools
   H=(-H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream')

   SESSION=$(curl -s -D - -o /dev/null "${H[@]}" $MCP \
     -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"curl","version":"0"}}}' \
     | awk 'tolower($1)=="mcp-session-id:" {print $2}' | tr -d '\r')
   curl -s "${H[@]}" -H "Mcp-Session-Id: $SESSION" $MCP -d '{"jsonrpc":"2.0","method":"notifications/initialized"}'
   ```
3. List the tools this user may see:
   ```bash
   curl -s "${H[@]}" -H "Mcp-Session-Id: $SESSION" $MCP \
     -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
     | sed -n 's/^data: //p' | jq -r '.result.tools[].name'
   ```
4. Call an allowed tool:
   ```bash
   curl -s "${H[@]}" -H "Mcp-Session-Id: $SESSION" $MCP \
     -d '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"pyats_run_show_command","arguments":{"device_name":"R1","command":"show version"}}}' \
     | sed -n 's/^data: //p' | jq -r '.result.content[0].text | fromjson | .raw_output' | head -3
   ```
5. Try a config tool. As the viewer this prints `403` and the call never
   reaches pyATS. **As the admin it really applies the config**, creating
   `Loopback99` on R1:
   ```bash
   curl -s -o /dev/null -w '%{http_code}\n' "${H[@]}" -H "Mcp-Session-Id: $SESSION" $MCP \
     -d '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"pyats_configure_device","arguments":{"device_name":"R1","config_commands":"interface Loopback99"}}}'
   ```

The same commands work in bash and zsh. Repeat with
`username=netops-admin-user` to see all 34 tools.

## Step 4b: Use it from Claude Code

Claude Code logs you in through Keycloak by itself: no script, no password
in the terminal. Any user of the **kong** realm can sign in:

| Username | Password | Keycloak group | Tools in Claude Code |
|---|---|---|---|
| `netops-viewer-user` | `DEMO_USER_PASSWORD` (default `kong`) | `netops-viewer` | 17 read-only tools |
| `netops-admin-user` | `DEMO_USER_PASSWORD` (default `kong`) | `netops-admin` | all 34, including config changes |

1. Start `claude` in this directory (CLI or VS Code extension) and run
   `/mcp`. The `pyats` server shows as **needs authentication**: Kong
   answered 401 and told Claude Code where to log in.
   [.claude/settings.json](../.claude/settings.json) pre-approves the
   server, so there's no approval prompt.
2. Select `pyats` → **Authenticate**. Your browser opens the **Keycloak
   login page** of the `kong` realm. Sign in as one of the users above.
   (From a shell, `claude mcp login pyats` does the same.)
3. Keycloak sends the browser back to `http://localhost:33418/callback`,
   the page says you can close it, and `/mcp` shows `pyats` as connected,
   with 17 tools for the viewer or 34 for the admin. That tool list is Kong's
   answer to "what may this user do": the tools the user's groups don't
   allow are not in it.
4. Ask something like *"List all interfaces of R1"*. As the viewer, a
   request to change config fails, because Claude Code never sees the
   config tools.
5. To act as the other user, pick `pyats` in `/mcp` → **Clear
   authentication**, then **Authenticate** again. Keycloak remembers your
   browser session, so to switch user, log out first at
   http://localhost:8080/realms/kong/account (or use a private window).
   To keep the user and change their tools instead, see
   [Change what a user may do](#change-what-a-user-may-do).

Claude Code keeps the tokens in its own credential store and refreshes the
access token by itself while your Keycloak session lasts. When it ends,
`/mcp` shows **needs authentication** again.

**If `/mcp` shows the server as failed:**
- The browser opens `http://localhost:8010/authorize` and Kong answers
  *no Route matched*: Claude Code found no OAuth discovery at Kong and
  assumed Kong itself is the login server. Check the data plane is 2.3 or
  later and that `./keycloak/test-mcp-acl.sh` shows the Protected Resource
  Metadata. Claude Code remembers the failed discovery, so then run
  `claude mcp logout pyats` and authenticate again.
- *Invalid parameter: redirect_uri* in the browser: the callback port
  Claude Code used isn't `33418`. Check `oauth.callbackPort` with
  `claude mcp get pyats`, and that another `pyats` entry (`claude mcp list`)
  isn't shadowing the one in [.mcp.json](../.mcp.json).
- *does not support dynamic client registration*: Claude Code isn't using
  the `clientId` from [.mcp.json](../.mcp.json); same checks as above.
- 401 again right after logging in: the token's issuer doesn't match.
  Keycloak must be reached as `localhost:8080` in the browser (the issuer
  is pinned to it with `KC_HOSTNAME`).
- 403 right after logging in: the user is in neither group. Add them in
  Keycloak and authenticate again.
- Still the old tool count after changing a user's group: Claude Code is
  using the token it already had. Clear authentication and authenticate
  again (or reload the VS Code window, which may keep the old connection).
- `claude mcp get pyats` says *Rejected*: remove `pyats` from
  `disabledMcpjsonServers` in your `.claude/settings.local.json`.

How the login works is described in
[Connecting Claude Code](implementation.md#3-connecting-claude-code).

### Sign in as yourself

The demo users work, but the demo is more convincing when the person in
Claude Code is you. Claude Code doesn't pass your Claude account to MCP
servers, so Kong only knows who signed in at Keycloak. Create a Keycloak
user with the same email as your Claude Code account and sign in as that
user. In production, Keycloak would hand the login to the corporate SSO that
Claude also uses, so this match would come from the company directory
instead of from you.

- **Admin console:** http://localhost:8080 → `admin` / `KEYCLOAK_ADMIN_PASSWORD` → realm
  **kong** → **Users** → **Add user**. Use your email as both **Username**
  and **Email**, turn on **Email verified**, then **Create**. On
  **Credentials**, set a password with **Temporary** on, so Keycloak makes
  you choose your own at the first login. On **Groups** → **Join Group**,
  pick `netops-viewer`.
- **CLI** (replace `you@cisco.com`; start in `netops-viewer`):
  ```bash
  ME=you@cisco.com GROUP=netops-viewer KC=http://localhost:8080
  ADMIN=$(curl -s $KC/realms/master/protocol/openid-connect/token \
    -d client_id=admin-cli -d username=admin -d "password=${KEYCLOAK_ADMIN_PASSWORD:-admin}" -d grant_type=password | jq -r .access_token)
  H=(-H "Authorization: Bearer $ADMIN" -H "Content-Type: application/json")

  curl -s -X POST $KC/admin/realms/kong/users "${H[@]}" -d '{
    "username": "'"$ME"'", "email": "'"$ME"'", "emailVerified": true, "enabled": true,
    "credentials": [{"type": "password", "value": "'"${DEMO_USER_PASSWORD:-kong}"'", "temporary": true}]}'
  USER_ID=$(curl -s "$KC/admin/realms/kong/users?username=$ME&exact=true" "${H[@]}" | jq -r '.[0].id')
  GROUP_ID=$(curl -s "$KC/admin/realms/kong/groups?search=$GROUP&exact=true" "${H[@]}" \
    | jq -r --arg g "$GROUP" '.[] | select(.name == $g) | .id')
  curl -s -X PUT "$KC/admin/realms/kong/users/$USER_ID/groups/$GROUP_ID" "${H[@]}"
  ```

Personal users aren't in [keycloak/setup.sh](../keycloak/setup.sh), so
nobody's email ends up in the repository. They live in Keycloak's database
and survive `docker compose down`, but not `down -v`.

Then in Claude Code: `/mcp` → `pyats` → **Authenticate** (or
`claude mcp login pyats`), and sign in with your email and the password you set. Keycloak
asks for a new password and possibly your first and last name. The Splunk
dashboard then shows your email as the `user` of every tool call.

### Change what a user may do

Access follows Keycloak group membership, so changing a user's tools means
changing their group. Nothing changes in Kong or in Claude Code's
configuration.

1. **Move the user to the other group.** http://localhost:8080 → `admin` /
   `admin` → realm dropdown **kong** (not **master**) → **Users** → the
   user → **Groups**. Tick the current group → **Leave**, then **Join
   Group** → tick the other group → **Join**.
2. **Get a new token in Claude Code.** The token Claude Code holds still
   carries the old group until it's replaced, and Kong only looks at the
   token. Either:
   - `/mcp` → `pyats` → **Clear authentication** → **Authenticate**, or
   - `claude mcp logout pyats && claude mcp login pyats` in a terminal.

   You're still logged in to Keycloak in the browser, so the login page
   doesn't even show: Keycloak sends you straight back with a token that
   carries the new group.
3. `/mcp` now shows `pyats` with 34 tools for `netops-admin` or 17 for
   `netops-viewer`.

This differs from step 5 above: there you sign in as a *different user*, so
you log out of Keycloak first. Here you stay the *same user*, and only what
that user may do changes.

### Demo: same person, two roles

1. Signed in as yourself in `netops-viewer`, ask Claude Code *"Show me the
   interfaces of R1"*: it works.
2. Ask *"Configure a Loopback99 on R1"*: Claude Code can't, because the
   config tools aren't in its tool list. Kong never offered them.
3. In the Keycloak admin console, move yourself to `netops-admin`
   ([Change what a user may do](#change-what-a-user-may-do)). Point out
   that this is the only change: no gateway config, no Claude Code config.
4. Clear authentication and authenticate again in `/mcp`: 34 tools.
5. Repeat the configuration request: this time it works, and **it really
   creates `Loopback99` on R1**.
6. With [observability](#step-5-optional-observe-mcp-tool-use-in-splunk-cloud)
   on, show the Splunk dashboard: the same `user` in both rounds, with
   `role` `netops-viewer` and then `netops-admin`.
7. Move yourself back to `netops-viewer` for the next run.

### User not authenticated = MCP tools not authorized

Until someone signs in, Claude Code has no tools from `pyats` at all:
`/mcp` lists the server as needing authentication, and Kong rejects every
request without a valid token.

### Read-only user authenticated = Queries, but no configuration pushing

After signing in at Keycloak as `netops-viewer-user`, `/mcp` shows that the
MCP server is available. The tools at our reach are read-only:

![Claude Code Valid Read-only 1](images/claude-code-valid-readonly-1.png)
![Claude Code Valid Read-only 2](images/claude-code-valid-readonly-2.png)

Any attempt to push configurations will fail because Claude Code simply doesn't have access to the tools for it:

![Claude Code Valid Read-only 3](images/claude-code-valid-readonly-3.png)

### Admin user = Queries and configuration pushing

After clearing the authentication and signing in as `netops-admin-user`,
all the tools are available:

![Claude Code Valid Admin 1](images/claude-code-valid-admin-1.png)

Everything is allowed, including pushing new configurations:

![Claude Code Valid Admin 2](images/claude-code-valid-admin-2.png)

## Step 5 (optional): Observe MCP tool use in Splunk Cloud

The `observability` compose profile adds Vector. An `http-log` policy on
`pyats-tools` makes the AI Gateway POST a log record for every MCP request
to Vector. Vector turns each record into one event per JSON-RPC call and
sends it to Splunk Cloud's HTTP Event Collector (HEC), where a dashboard
shows them.

```mermaid
flowchart LR
    dp["kong-ai-dp<br/>policy mcp-http-log"] -- "http-log JSON" --> v["vector<br/>:9880/kong"]
    v -- "HEC over HTTPS<br/>one event per MCP call" --> s[("Splunk Cloud<br/>index kong_mcp")]
    s --> d["MCP tool usage<br/>dashboard"]
```

1. Prepare Splunk Cloud and `.env`: create the index, the HEC token and
   the dashboard, and put the endpoint and tokens in `.env`. The
   [Set it up](observability.md#set-it-up) section of the observability
   guide covers both ways: `./splunk/setup.sh`, or by hand in Splunk Web.
   It also shows how to test the HEC token with one `curl`.
2. Start Vector:
   ```bash
   docker compose --profile observability up -d
   ```
   If Vector was already running, add `--force-recreate vector` so it picks
   up the new `.env`.
3. Create the `mcp-http-log` policy and attach it to `pyats-tools`:
   ```bash
   ./konnect/create-mcp-observability.sh
   ```

> [!NOTE]
> **🖥️ See it in Konnect:** https://cloud.konghq.com → **AI Gateway** → **ai_gateway_1** → **Policies** → **MCP logs to Vector**, and **MCP servers** → **pyATS Tools** → **Policies**
>
> The `mcp-http-log` policy of type HTTP Log, posting to
> `http://vector:9880/kong`, and the same policy attached to the pyATS
> Tools MCP server.
>
> **Manually:** add an HTTP Log policy with that endpoint (method `POST`,
> content type `application/json`), then attach it to pyATS Tools.
> `./konnect/create-mcp-observability.sh remove` detaches and deletes it.

![Kong MCP Policies](images/konnect-mcp-policies.png)
![Kong MCP Tools Policy](images/konnect-tools-policy.png)

4. Use the MCP server (Claude Code, step 4a, or `./keycloak/test-mcp-acl.sh`),
   then open Splunk Web → **Search & Reporting** → **Dashboards** → **MCP
   tool usage (Kong AI Gateway)**.

What each event contains, what the dashboard shows and how the pieces work
are explained in the [observability guide](observability.md).

**If no events arrive:** first check `docker logs vector` for HEC errors
(see [Troubleshooting](observability.md#troubleshooting)). Then check
`docker logs kong-ai-dp | grep http-log`. A "connection refused" for
`vector:9880` after recreating the `vector` container means Kong still has
its old IP address cached; restart `kong-ai-dp` or wait for the DNS entry to
expire. Konnect takes a few seconds to push the policy to the data plane.

To stop sending logs, run `./konnect/create-mcp-observability.sh remove`,
then `docker compose --profile observability down`. The events already in
Splunk stay in the `kong_mcp` index until its retention period ends.

## Ports

| Port | Service |
|---|---|
| 8010 / 8453 | AI Gateway proxy (http / https) |
| 8110 | AI Gateway status |
| 8080 | Keycloak (loopback only), its admin console, and the login page Claude Code opens |
| 33418 | Claude Code's OAuth callback (only while you sign in) |

Vector (9880), `cisco-guard` and `pyats-mcp` are reachable only inside the Docker
network: only Kong reaches the last two.

## Debugging pyats-mcp directly

`pyats-mcp` isn't published on the host, so nothing reaches it except
through Kong. Call it from a container on the same network:

```bash
docker run --rm --network kong-workshop curlimages/curl -s -X POST \
  http://pyats-mcp:8080/mcp \
  -H "Authorization: Bearer ${PYATS_MCP_HTTP_TOKEN:-workshop-pyats-mcp-token}" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"curl","version":"0"}}}'
```

If you really need it on `localhost:8081`, add the debug override. This skips
the Keycloak login, the tool rules and the Splunk logging, and only the
shared bearer token protects it, so switch it off when you're done:

```bash
docker compose -f docker-compose.yml -f docker-compose.debug.yml up -d pyats-mcp
docker compose up -d --force-recreate pyats-mcp      # back to the safe setup
```

## Undo / tear down

```bash
docker compose --profile observability down   # add -v to also delete Keycloak's database
```

To remove the access control in Konnect, drop the `access` block and tools
from `pyats-tools` (UI or a PUT), then delete the `keycloak-kong` auth
strategy and the two AI Consumer Groups.

> [!NOTE]
> **🖥️ See it in Konnect:** https://cloud.konghq.com → **AI Gateway** → **ai_gateway_1** → **MCP servers** → **pyATS Tools** (ACLs, Tools, Policies), **Auth Strategies**, **Consumer Groups** and **Policies**
>
> After cleanup, pyATS Tools has no ACLs, tool rules or policies, and the
> auth strategy, consumer groups and `mcp-http-log` policy are gone.
>
> **Manually:** every step above can be done in the UI. Detach things from
> pyATS Tools first (ACLs, tools, policies), then delete the auth strategy,
> the consumer groups and the policy themselves.

---

[📖 Overview](../README.md) · [🏗️ Architecture](architecture.md) · [🔧 Implementation](implementation.md) · **🚀 Run it yourself** · [🔐 Duo](duo.md) · [🧩 cisco-guard](guard.md) · [🛡️ AI Defense](ai-defense.md) · [📊 Observability](observability.md)
