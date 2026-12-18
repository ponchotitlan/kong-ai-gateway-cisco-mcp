# Cisco Duo: multi-factor login

[📖 Overview](../README.md) · [🏗️ Architecture](architecture.md) · [🔧 Implementation](implementation.md) · [🚀 Run it yourself](run-it-yourself.md) · **🔐 Duo** · [🧩 cisco-guard](guard.md) · [🛡️ AI Defense](ai-defense.md) · [📊 Observability](observability.md)

Duo appears twice in this PoC, and they are different things:

| Where | Duo application | When it asks | Doc |
|---|---|---|---|
| **Login** | Web SDK (Universal Prompt) | Once per login, for every user | this page |
| **Per-call push** | Auth API | Only on the listed dangerous tools, once per call | [cisco-guard](guard.md#duo-approval) |

Keycloak keeps the users and their groups. **Duo does the authenticating**:
every browser login, Claude Code's included, is password **then** a Duo
prompt on your phone. Kong accepts a token only if it carries proof that the
Duo step ran.

- [How it works](#how-it-works)
- [Set it up](#set-it-up)
- [Log in from Claude Code](#log-in-from-claude-code)
- [What a token contains](#what-a-token-contains)
- [Tests](#tests)
- [What this does and doesn't cover](#what-this-does-and-doesnt-cover)
- [Troubleshooting](#troubleshooting)

## How it works

```mermaid
sequenceDiagram
    autonumber
    participant U as User (browser)
    participant K as Keycloak
    participant D as Duo
    participant C as Claude Code
    participant G as Kong AI Gateway

    C->>U: open the login page
    U->>K: username + password
    K->>D: send the browser to the Duo Universal Prompt
    D->>U: push to the phone
    U->>D: approve
    D->>K: signed result (allow, for this user), via /realms/kong/duo-callback
    Note over K: Keycloak checks the signature, the state,<br/>and that Duo approved the same user.<br/>Only then it records "Duo ran" in the session.
    K->>C: token: groups + amr = [pwd, duo]
    C->>G: MCP request + token
    Note over G: valid signature, group, AND amr contains duo
    G-->>C: only the tools for the user's group
```

Three things carry the design:

- **A Keycloak login step** ([keycloak/duo-authenticator](../keycloak/duo-authenticator)),
  written on Duo's official Java SDK. It fails closed: Duo unreachable,
  denied, a different user, a replayed callback, missing configuration - the
  login ends. There's no fail-open mode.
- **A query-free callback URL.** Duo is sent back to
  `/realms/kong/duo-callback`, which forwards to the real login step. Duo's SDK
  doesn't percent-encode the redirect URI, so giving Duo Keycloak's own login
  URL (it has a query string) makes Duo reject the request with
  `client_id: ['Not a valid string.']`. The callback finds the login step by
  Duo's random, single-use `state`, so it can't be used as an open redirect.
- **The proof is a session note, not a setting.** Only that step sets it, and a
  token mapper turns it into the `amr` claim. A token from any other route
  (the password grant, a copied flow, a forged token) can't have it.
- **Kong checks the proof**, not just the signature: the `keycloak-kong` auth
  strategy requires `amr` to contain `duo`
  ([konnect/create-mcp-acl.sh](../konnect/create-mcp-acl.sh), `REQUIRE_DUO`).
  Roles stay in Keycloak groups, as before.

The Duo secret lives only in the Keycloak container's environment. It isn't in
Keycloak's database, in a realm export or in the repo.

## Set it up

1. **Duo Admin Panel:** *Applications → Protect an Application → Web SDK →
   Protect*. Copy the **Client ID**, **Client secret** and **API hostname**.
   *Users → Add User* with a username **equal to the Keycloak username**
   (`netops-admin-user`, `netops-viewer-user`) and enrol a phone with Duo
   Mobile.
2. **`.env`** (see [.env.example](../.env.example)):
   ```
   DUO_CLIENT_ID=...
   DUO_CLIENT_SECRET=...
   DUO_API_HOST=api-xxxxxxxx.duosecurity.com
   ```
3. **Build and start Keycloak with the Duo step.** The image is stock Keycloak
   plus one jar; the first build downloads Maven and Duo's SDK:
   ```bash
   docker compose build keycloak
   docker compose up -d keycloak
   ```
4. **Add Duo to the login** (run by `keycloak/setup.sh` as soon as the `DUO_*`
   values are in `.env`):
   ```bash
   ./keycloak/setup.sh
   ```
   This creates the `browser-duo` flow (password form, then Duo, both
   REQUIRED), binds it as the realm's browser flow, adds the `duo-mfa` scope
   with the `amr` mapper to the `claude-code` client, turns off password reset
   and self-registration (both would log someone in without the flow) and ends
   all existing sessions, so nobody keeps an old single-sign-on session that
   skipped Duo. It's safe to re-run.
5. **Make Kong require the proof:**
   ```bash
   ./konnect/create-mcp-acl.sh
   ```
   Tokens without `amr` containing `duo` now get a 403, **including the one a
   Claude Code session logged in before this step holds.**

> [!NOTE]
> **🖥️ See it in Keycloak:** http://localhost:8080 → realm **kong** → **Authentication** → flow **browser-duo** (and **Realm settings** to confirm it's bound), and **Client scopes** → **duo-mfa** → **Mappers**.
>
> The step is named **Duo Universal Prompt (MFA)**, **Required**, below
> **Username Password Form**.

> [!NOTE]
> **🖥️ See it in Konnect:** https://cloud.konghq.com → **AI Gateway** → **Auth Strategies** → **keycloak-kong**
>
> The strategy now also has a *roles claim* `amr` and *required roles* `duo`.

## Log in from Claude Code

```bash
claude mcp logout pyats
claude mcp login pyats
```

The browser opens Keycloak. Sign in with the demo user's password, approve the
push, and Claude Code shows the server as authenticated with the tools for that
user's group.

To see what that login produces without Claude Code, run the same flow
yourself: `./duo/tests/login.sh`. It opens the browser, waits for you to
approve the push, then prints the token's claims and Kong's answer.

## What a token contains

```json
{
  "preferred_username": "netops-admin-user",
  "groups": ["netops-admin"],
  "amr": ["pwd", "duo"],
  "exp": "5 minutes after iat"
}
```

`groups` picks the tools, `amr` proves Duo. Both are checked on every request.

## Tests

| Script | Needs | What it proves |
|---|---|---|
| [duo/tests/test-duo-gate.sh](../duo/tests/test-duo-gate.sh) | Keycloak with Duo | A correct password alone ends at the Duo prompt, never at a token; Duo itself accepts the request; a bogus Duo answer and a replayed callback are refused. Sends no push. |
| [duo/tests/test-duo-kong.sh](../duo/tests/test-duo-kong.sh) | Keycloak, Kong, the test client | A validly signed admin token with the Duo proof gets through Kong; the same token without it, or with `amr` lacking `duo`, gets a 403. |
| [duo/tests/login.sh](../duo/tests/login.sh) | Keycloak, Kong, you and your phone | The real login: push, token claims, Kong's answer. |
| [keycloak/test-hardening.sh](../keycloak/test-hardening.sh) | Keycloak (Kong for some checks) | No way around the login: no password grant, Duo required in the flow, forged tokens refused. |

`test-duo-kong.sh` and `test-mcp-acl.sh` run unattended through the password
grant of the `mcp-client` test client. That client can't do a browser login,
so with `ENABLE_TEST_CLIENT=true` it gets a **hard-coded** `amr` claim plus
`amr_test_only=true`. **That is a Duo bypass.** Use it only while testing, then
run `./keycloak/setup.sh` without the flag, which deletes the client.

```bash
ENABLE_TEST_CLIENT=true ./keycloak/setup.sh
./duo/tests/test-duo-kong.sh
./keycloak/test-mcp-acl.sh
./keycloak/setup.sh            # removes the client, and the bypass
./keycloak/test-hardening.sh
```

## What this does and doesn't cover

- **MFA happens at login**, not on every request. After you approve, the
  5-minute access token is renewed silently for up to 30 idle minutes /
  10 hours (`SSO_IDLE`, `SSO_MAX`). Disabling a user in Duo or Keycloak stops
  them at the next renewal, within minutes.
- **A push is required only on the listed tools.** Duo MFA runs once, at login.
  After that, only the 12 tools in [guard/policy.yaml](../guard/policy.yaml)
  (config changes and code running) ask for a Duo push, one per call. It is
  **not** MFA on every request: read-only tools and the tool list never ask.
  See [cisco-guard](guard.md#duo-approval).
- **Duo decides who passes the prompt; Keycloak decides what they may do.**
  Duo knows nothing about groups.
- **Users must exist in both**, with the same username. A Keycloak user
  without a Duo account is stopped at the prompt (Duo's enrolment or an error).

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| Login page says "Two-step verification is unavailable right now" | Keycloak can't reach Duo. `docker logs keycloak \| grep -i duo`. *PKIX path building failed*: a TLS-inspecting proxy re-signs Duo's certificate. Set `DUO_CA_FILE=/etc/duo/ca.pem` in `.env` (trusts `cisco-ca.pem`) and `docker compose up -d --force-recreate keycloak`. |
| "Two-step verification is not available. Contact your administrator." | The container has no `DUO_*` values. Check `.env`, then `docker compose up -d --force-recreate keycloak`. |
| Duo page shows `{"error": "invalid_request", "error_description": "client_id: ['Not a valid string.']"}` | Keycloak is running an old build that sends Duo its login-step URL. `docker compose build keycloak && docker compose up -d --force-recreate keycloak`, then `./duo/tests/test-duo-gate.sh` (it asks Duo to validate the request). |
| Callback page says "This login has expired or was already used" | The `state` was used once already or older than 10 minutes. Start the login again from the application. |
| Duo page says **"Access denied. Your Duo account doesn't have access to this application"** | Duo refuses that username for the *Web SDK* application. Run `./duo/tests/check-duo-user.py <the Keycloak username>`: `enroll` means Duo has no such user (the Duo username must equal the Keycloak username exactly, e.g. `alfsando@cisco.com`, not `alfsando`); `deny` means the user exists but is disabled / locked out or isn't in the application's **Permitted groups**. In the Admin Panel check *Users → the user* (status Active, a phone enrolled) and *Applications → the Web SDK app → Policy* (New User Policy, Permitted groups). |
| Duo Admin Panel shows **"Authentications stepped up"** for the user | Duo's risk-based policy wants a stronger factor from that IP. Cause: an automated request that looked like a new device, such as `check-duo-user.py` (Duo logs each probe as an attempt) or `test-duo-gate.sh` with `ASK_DUO=true`. Clear it under *Users → the user → Clear step-up*, or complete one real login with the stronger factor (e.g. Verified Push). Don't automate against a real user's Duo account. |
| Authentication Log says **"Application does not allow any users"** | The application's *Authorized groups* policy is on with no group selected, so it denies everyone. In *Applications → that app → Policy*, add the group your users belong to, or turn the policy off for a demo. Check both Duo applications (Web SDK for login, Auth API for pushes). |
| Duo says the user is unknown or not enrolled | The Duo username must equal the Keycloak username exactly. |
| "Duo approved a different user" in the Keycloak log | The Duo account's username differs from the Keycloak one (aliases, normalisation). |
| 403 from Kong right after setting this up | The token predates Duo. `claude mcp logout pyats && claude mcp login pyats`. |
| Logging in skips the Duo prompt | Another realm flow is in use. `./keycloak/test-hardening.sh` shows which flow is bound. |
| `provider duo-universal-mfa not found` | The running Keycloak is the stock image. `docker compose build keycloak && docker compose up -d keycloak`. |
