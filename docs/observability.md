# Observability: who used which MCP tool

[📖 Overview](../README.md) · [🏗️ Architecture](architecture.md) · [🔧 Implementation](implementation.md) · [🚀 Run it yourself](run-it-yourself.md) · [🔐 Duo](duo.md) · [🧩 cisco-guard](guard.md) · [🛡️ AI Defense](ai-defense.md) · **📊 Observability**

The AI Gateway logs every MCP request. This guide explains how those logs
reach a Splunk Cloud dashboard, how to set them up, what they contain, and
how to search them. [Set it up](#set-it-up) prepares `.env` and Splunk
Cloud. [Step 5 of Run it yourself](run-it-yourself.md#step-5-optional-observe-mcp-tool-use-in-splunk-cloud)
then switches it on in Kong.

- [Set it up](#set-it-up)
  - [1. Gather what you need from Splunk Cloud](#1-gather-what-you-need-from-splunk-cloud)
  - [2. Fill in .env](#2-fill-in-env)
  - [3. Create the index, HEC token and dashboard](#3-create-the-index-hec-token-and-dashboard)
  - [4. Check that HEC accepts events](#4-check-that-hec-accepts-events)
  - [5. Start Vector and attach the Kong policy](#5-start-vector-and-attach-the-kong-policy)
- [What's in an event](#whats-in-an-event)
- [The dashboard](#the-dashboard)
- [Searches to try](#searches-to-try)
- [How the observability stack works](#how-the-observability-stack-works)
  - [What happens when someone calls a tool](#what-happens-when-someone-calls-a-tool)
  - [Vector: the sorting center](#vector-the-sorting-center)
  - [Splunk Cloud: storage, search and dashboards](#splunk-cloud-storage-search-and-dashboards)
  - [One tool call, four shapes](#one-tool-call-four-shapes)
- [Troubleshooting](#troubleshooting)

## Set it up

Three things have to exist in Splunk Cloud before Vector can send events,
and `.env` has to point at them:

| In Splunk Cloud | Why | In `.env` |
|---|---|---|
| Index `kong_mcp` | Where the events are stored | `SPLUNK_INDEX` |
| HEC token `kong-mcp`, allowed to write to `kong_mcp` | How Vector authenticates | `SPLUNK_HEC_TOKEN`, `SPLUNK_HEC_ENDPOINT` |
| Dashboard **MCP tool usage (Kong AI Gateway)** | What you look at | — |

[splunk/setup.sh](../splunk/setup.sh) creates all three (option A below).
You can also click them together in Splunk Web (option B).

### 1. Gather what you need from Splunk Cloud

1. **Your stack name.** It's the `<stack>` in the address you log in to,
   `https://<stack>.splunkcloud.com`.
2. **Whether it's a trial.** Free trial stacks have names like
   `prd-p-ab1cd`. They work, but differ in three ways: HEC listens on port
   8088 with a self-signed certificate, the Admin Config Service (ACS)
   isn't available, and HEC may be switched off until you enable it
   (option B, step 2).
3. **An admin user.** You need the `sc_admin` role (`admin` on trials) to
   create indexes, HEC tokens and shared dashboards.
4. **An authentication token**, only for option A. `splunk/setup.sh` uses
   it to call ACS and the REST API on your behalf:
   1. Splunk Web → **Settings** → **Tokens**.
   2. If the page says token authentication is disabled, click **Enable
      Token Authentication**.
   3. **New Token**: **User** = your user, **Audience** = `kong-mcp setup`,
      **Expiration** = for example `+30d`. Click **Create**.
   4. Copy the token right away. Splunk shows it only once.

### 2. Fill in .env

Copy the Splunk block from [.env.example](../.env.example) into `.env` and
fill it in:

```bash
SPLUNK_STACK=<stack>
SPLUNK_TOKEN=<authentication token from step 1>
SPLUNK_INDEX=kong_mcp
SPLUNK_HEC_ENDPOINT=https://http-inputs-<stack>.splunkcloud.com
SPLUNK_HEC_VERIFY_TLS=true
SPLUNK_HEC_TOKEN=<hec-token>
```

| Variable | Used by | Value |
|---|---|---|
| `SPLUNK_STACK` | `setup.sh` | The `<stack>` in `https://<stack>.splunkcloud.com` |
| `SPLUNK_TOKEN` | `setup.sh` | The authentication token from step 1. Not needed for option B. |
| `SPLUNK_INDEX` | `setup.sh`, Vector | Index name. Keep `kong_mcp` unless you have a naming convention. |
| `SPLUNK_HEC_ENDPOINT` | Vector | Paid stack: `https://http-inputs-<stack>.splunkcloud.com`. Trial: `https://<stack>.splunkcloud.com:8088`. No path; Vector adds `/services/collector/event`. |
| `SPLUNK_HEC_VERIFY_TLS` | Vector | `true` on paid stacks, `false` on trials (self-signed certificate) |
| `SPLUNK_HEC_TOKEN` | Vector | The HEC token. Option A writes it for you; with option B, paste it in. |

`.env` is in `.gitignore`, so the tokens stay on your machine.

### 3. Create the index, HEC token and dashboard

#### Option A: run the script

```bash
./splunk/setup.sh
```

It reuses whatever already exists, so it's safe to run again:

1. Creates the event index `SPLUNK_INDEX`, searchable for 90 days, through
   ACS.
2. Creates the HEC token `kong-mcp` through ACS, with source type
   `kong:mcp` and `SPLUNK_INDEX` as its default and only allowed index.
   The token is written to `.env` as `SPLUNK_HEC_TOKEN`.
3. Uploads [splunk/mcp-tools.json](../splunk/mcp-tools.json) as the Dashboard Studio dashboard
   `kong_mcp_tools` in the **Search & Reporting** app, through the REST API
   on port 8089, and shares it with everyone who can use the app.
4. Checks that `SPLUNK_HEC_ENDPOINT` answers and that `SPLUNK_HEC_TOKEN` is
   accepted, without storing anything. On a trial stack, it also checks
   that the endpoint and TLS setting are the trial ones.

Every call has a 30-second limit. When a step can't run, the script says
which step to do by hand in option B. Two limits are common:

- **Trial stacks have no ACS.** ACS accepts the connection but never
  answers, so the script skips steps 1 and 2 for stacks named `prd-p-…`.
  Do B1 and B2 by hand. `FORCE_ACS=1 ./splunk/setup.sh` tries ACS anyway.
- **Port 8089 only answers allow-listed IP addresses**, so step 3 times
  out. Either do B3 by hand, or add your public IP to the `search-api` allow
  list and run the script again:
  ```bash
  curl -X POST "https://admin.splunk.com/$SPLUNK_STACK/adminconfig/v2/access/search-api/ipallowlists" \
    -H "Authorization: Bearer $SPLUNK_TOKEN" -H "Content-Type: application/json" \
    -d "{\"subnets\": [\"$(curl -s https://ifconfig.me)/32\"]}"
  ```
  The change takes a few minutes to apply.

#### Option B: click it together in Splunk Web

**B1. Index**

1. **Settings** → **Indexes** → **New Index**.
2. **Index name** `kong_mcp` (or your `SPLUNK_INDEX`), **Index data type**
   **Events**. Leave the rest at the defaults, or set the retention you
   want.
3. **Save**.

**B2. HEC token**

1. **Settings** → **Data inputs** → **HTTP Event Collector**.
2. Trial stacks only: **Global Settings** → **All Tokens** **Enabled** →
   **Save**. Paid stacks have HEC switched on already.
3. **New Token**:
   1. **Name** `kong-mcp`. Leave **Enable indexer acknowledgement**
      unchecked; Vector doesn't use it. **Next**.
   2. **Source type** → **Select** → type `kong:mcp`.
      **App context** **Search & Reporting**.
   3. **Allowed Indexes**: add `kong_mcp`. **Default Index**: `kong_mcp`.
      **Review** → **Submit**.
4. Copy the **Token Value** into `.env` as `SPLUNK_HEC_TOKEN`.

**B3. Dashboard**

1. Open the **Search & Reporting** app → **Dashboards** → **Create New
   Dashboard**.
2. **Dashboard Title** `MCP tool usage (Kong AI Gateway)`, **ID**
   `kong_mcp_tools`, **Permissions** **Shared in App**. Choose **Dashboard
   Studio** → **Absolute** → **Create**.
3. In the editor's toolbar, open **Source** (the `</>` icon). Replace the
   whole definition with the contents of
   [splunk/mcp-tools.json](../splunk/mcp-tools.json), then **Back**. If
   your index isn't `kong_mcp`, first replace every `index=kong_mcp` in the
   file with your index.
4. **Save**.

### 4. Check that HEC accepts events

Before involving Kong, send one test event with the values from `.env`
(add `-k` on a trial stack):

```bash
set -a; . ./.env; set +a
curl -s "$SPLUNK_HEC_ENDPOINT/services/collector/event" \
  -H "Authorization: Splunk $SPLUNK_HEC_TOKEN" \
  -d "{\"event\": {\"test\": \"hello from kong-mcp\"}, \"index\": \"$SPLUNK_INDEX\", \"sourcetype\": \"kong:mcp\"}"
```

`{"text":"Success","code":0}` means the endpoint, token and index work.
The event shows up in a search for `index=kong_mcp test=*` within a few
seconds. It has no `method` or `action`, so the dashboard ignores it. Any
other answer is explained under [Troubleshooting](#troubleshooting).

### 5. Start Vector and attach the Kong policy

```bash
docker compose --profile observability up -d   # add --force-recreate vector after changing .env
./konnect/create-mcp-observability.sh
```

Then use the MCP server and open the dashboard. More detail on the Kong
side is in
[step 5 of Run it yourself](run-it-yourself.md#step-5-optional-observe-mcp-tool-use-in-splunk-cloud).

## What's in an event

Each event Vector sends to Splunk (index `kong_mcp`, sourcetype `kong:mcp`)
has:

| Field | Meaning |
|---|---|
| `_time` | When Kong received the request |
| `user` | Keycloak `preferred_username` (the `X-Authenticated-User` header), `anonymous` without a token |
| `role` | The Keycloak groups (= AI Consumer Groups), from the `X-Authenticated-Groups` header Kong sets from the `groups` claim; falls back to the AI Consumer name |
| `method`, `tool` | JSON-RPC method (`tools/call`, `tools/list`, ...) and tool name |
| `action` | `allow`, `deny` (blocked by a tool ACL, 403, never reaches pyATS) or `reject` (401, no valid token) |
| `status`, `latency_ms` | HTTP status Kong returned; time pyATS took to answer |
| `arguments`, `request` | Tool arguments; the inbound JSON-RPC request |
| `response`, `result` | The outbound JSON-RPC reply; the tool's text output |
| `is_error`, `error` | JSON-RPC error or `isError` in the tool result |
| `level` | `info`, `warn` (denied or rejected) or `error` (the tool failed) |
| `session`, `rpc_id`, `client_ip`, `kong_request_id` | MCP session, JSON-RPC id, caller IP, Kong's request ID |

Splunk extracts every field at search time, so all of them can be filtered
on with no props or field extractions to configure. Kong redacts the
`Authorization` header before logging, so tokens are never stored. A denied
call has no request or reply in its event: Kong blocks it before it reaches
pyATS, and the AI Gateway logs only the decision and the tool name.

## The dashboard

**Search & Reporting** → **Dashboards** → **MCP tool usage (Kong AI
Gateway)**, a Dashboard Studio dashboard in Absolute layout, from
[splunk/mcp-tools.json](../splunk/mcp-tools.json):

| Panel | What it shows | SPL (filters left out) |
|---|---|---|
| Tool calls, Denied by ACL, Tool errors, Active users, Rejected | Totals for the time range | `… method="tools/call" \| stats count`, `action="deny"`, `is_error=true`, `stats dc(user)`, `action="reject"` |
| Tool calls by tool / by user | Stacked column charts over time | `… \| timechart count BY tool` |
| Who called what | Table; click a row to filter on that user | `… \| stats count BY user role tool action` |
| Tool latency through Kong | Average latency per tool | `… action="allow" \| timechart avg(latency_ms) BY tool` |
| Tool calls (when, who, what) | Every call with its arguments and result | `… \| table when user role tool action status latency_ms arguments result error` |
| Inbound request and outbound reply | Event list; expand an event for the full JSON | `…` |

The **User**, **Role**, **Tool** and **Decision** dropdowns fill
themselves from the data, and there is a time picker (default: last hour).
Every search refreshes every 30 seconds.

The definition is plain Dashboard Studio JSON:

- **Layout:** `layout.type` is `absolute`, on a 1440 × 1960 canvas that
  scales to the window (`display: auto-scale`). Each panel's position and
  size, in pixels, is in `layout.structure`. Drag panels in the editor and
  save, or edit the numbers in **Source**.
- **Searches:** the `dataSources` (`ds_*`). Each starts with
  `index=kong_mcp sourcetype="kong:mcp"`, which `splunk/setup.sh` rewrites
  from `SPLUNK_INDEX`. The time range and 30-second refresh come from
  `defaults`.
- **Filters:** the `inputs`. Each dropdown gets its values from its own
  search (`ds_input_*`), with **All** (`*`) added in front, and sets a
  token (`$user$`, `$role$`, `$tool$`, `$action$`) that every panel search
  uses. The time picker sets `$global_time.earliest$` and
  `$global_time.latest$`.
- **Click to filter:** **Who called what** has a `drilldown.setToken`
  event handler that sets `$user$` from the clicked row.

### The cisco-guard dashboard

[splunk/cisco-guard.json](../splunk/cisco-guard.json) is a second dashboard,
installed by the same `splunk/setup.sh`, for what Kong cannot see: the Duo
push decisions (approved, denied, timed out, Duo unreachable) and the AI
Defense verdicts (allowed, would block, blocked). The guard also writes a
`redaction` event (rule counts and a total, never the secret) when it removes
secrets from a result; the dashboard has no panel for it yet, search
`sourcetype="kong:guard" event=redaction`. The events are the
`cisco-guard` JSON lines described in [guard.md](guard.md) and
[ai-defense.md](ai-defense.md), forwarded by Vector. They never contain
tool arguments or results.

## Searches to try

Open **Search & Reporting** and try:

| Question | SPL |
|---|---|
| Everything one user did | `index=kong_mcp user="netops-viewer-user"` |
| Every denied tool call | `index=kong_mcp action=deny` |
| Calls to one tool, as a table | `index=kong_mcp tool="pyats_run_show_command" \| table _time user arguments result` |
| Calls slower than 5 seconds | `index=kong_mcp method="tools/call" latency_ms>5000` |
| Tool calls per user per hour | `index=kong_mcp method="tools/call" \| timechart span=1h count BY user` |
| Which devices each user touched | `index=kong_mcp method="tools/call" \| spath input=arguments \| stats values(device_name) BY user` |

## How the observability stack works

| Piece | Role |
|---|---|
| **Kong AI Gateway** | Writes a log record for every MCP request |
| **Vector** | Receives the records, reshapes them, forwards them |
| **Splunk Cloud** | Stores the events, answers searches in SPL, shows the dashboard |

Vector runs next to Kong in Docker and keeps nothing. Splunk Cloud does
everything after that.

```mermaid
flowchart LR
    kong["🛡️ Kong AI Gateway<br/><i>writes a record per request</i>"]
    vector["🔀 Vector<br/><i>reshapes and forwards</i>"]
    splunk[("☁️ Splunk Cloud<br/><i>index kong_mcp</i>")]
    you(["👤 You"])

    kong -- "HTTP POST<br/>raw JSON record" --> vector
    vector -- "HEC over HTTPS<br/>clean events" --> splunk
    you -- "browser<br/>dashboard and search" --> splunk
```

The log records don't pass through Konnect. The local data plane,
`kong-ai-dp`, sends them straight to Vector. Konnect only holds the
`mcp-http-log` policy that tells the data plane where to send them.

### What happens when someone calls a tool

```mermaid
sequenceDiagram
    autonumber
    actor U as netops-viewer-user
    participant G as Kong AI Gateway
    participant P as pyats-mcp
    participant V as Vector
    participant S as Splunk Cloud

    U->>G: tools/call pyats_run_show_command
    G->>P: forwards the call (ACL allows it)
    P-->>G: tool result
    G-->>U: tool result
    Note over G: After replying, Kong sends the log record<br/>in the background, so the user never waits for it
    G->>V: POST /kong with one JSON record
    V->>V: keep only what matters:<br/>who, tool, decision, request, reply
    V->>S: POST /services/collector/event (HEC token)
    Note over S: the dashboard refreshes every 30 s
```

### Vector: the sorting center

Vector is a small program that moves data from A to B and can change it on
the way. Every Vector config has the same three parts, and ours is
[observability/vector.yaml](../observability/vector.yaml):

```mermaid
flowchart LR
    subgraph vector["Vector (observability/vector.yaml)"]
        direction LR
        src["📥 <b>source</b> kong<br/>listens on :9880/kong<br/>for Kong's JSON"]
        tr["⚙️ <b>transform</b> mcp_events<br/>small script that picks<br/>and renames fields"]
        sink["📤 <b>sink</b> splunk<br/>posts events to<br/>Splunk HEC"]
        src --> tr --> sink
    end
    kong["Kong"] --> src
    sink --> splunk[("Splunk Cloud")]
```

- **Source:** where data comes in. Here, an HTTP endpoint that Kong posts to.
- **Transform:** what happens to it. Kong's record is large and nested. The
  script, written in Vector's language VRL, pulls out the user, role, tool,
  decision, latency, request and reply. One Kong record can hold several MCP
  calls, so it can become several events.
- **Sink:** where data goes out. Here, Splunk's HTTP Event Collector (HEC),
  using `SPLUNK_HEC_ENDPOINT`, `SPLUNK_HEC_TOKEN` and `SPLUNK_INDEX` from
  `.env`.

### Splunk Cloud: storage, search and dashboards

- **Index `kong_mcp`** stores the events. Each one keeps the full JSON as
  its raw text (`_raw`), with `_time` from Kong's timestamp.
- **HEC token `kong-mcp`** is the only way in. It may write only to
  `kong_mcp`, with sourcetype `kong:mcp`.
- **SPL** (Search Processing Language) queries the index. A search starts
  by picking events (`index=kong_mcp action=deny`), then pipes them through
  commands (`| stats count BY user`).
- **The dashboard** is a saved view whose panels are SPL searches.

[splunk/setup.sh](../splunk/setup.sh) creates the index and the token through
Splunk's Admin Config Service (ACS), and the dashboard through the REST API.
The [Run it yourself](run-it-yourself.md#step-5-optional-observe-mcp-tool-use-in-splunk-cloud)
step lists the manual equivalent of each.

### One tool call, four shapes

Follow one real call, `netops-viewer-user` running `show clock` on R1, as
it moves through the pipeline. The data changes shape at every step:

```mermaid
flowchart LR
    s1["<b>① Kong → Vector</b><br/>one big nested JSON record<br/>per HTTP request"]
    s2["<b>② Vector → Splunk</b><br/>one HEC event<br/>per MCP call"]
    s3["<b>③ Inside Splunk</b><br/>_time, index, sourcetype<br/>+ _raw JSON"]
    s4["<b>④ In a search</b><br/>rows with every<br/>field extracted"]
    s1 -- "VRL transform<br/>picks + renames" --> s2
    s2 -- "HEC: metadata<br/>split from event" --> s3
    s3 -- "SPL, JSON fields<br/>extracted at search time" --> s4
```

#### ① What Kong sends to Vector

The `http-log` policy POSTs one JSON record per HTTP request to
`http://vector:9880/kong`. It's Kong's standard log record (request,
response, latencies, consumer, route, service) plus an `ai.mcp` section the
AI Gateway adds for MCP traffic. Abridged; `◀` marks what Vector uses:

```jsonc
{
  "started_at": 1792420132861,                       // ◀ when (ms since epoch)
  "client_ip": "192.168.65.1",                       // ◀
  "consumer": { "username": "netops-viewer", "id": "c4329c63-…" },   // ◀ role
  "request": {
    "method": "POST", "uri": "/pyats-tools", "size": 1788,
    "headers": {
      "authorization": "REDACTED",                   // Kong never logs the token
      "x-authenticated-user": "netops-viewer-user",  // ◀ who
      "x-consumer-username": "netops-viewer",
      "mcp-session-id": "730c63ba3c864d7d8dc447b91bb3c50a",
      "user-agent": "curl/8.7.1"
    }
  },
  "response": {
    "status": 200,                                   // ◀
    "headers": { "x-kong-request-id": "4c351702abff7c630e74a644c17ea369", … }  // ◀
  },
  "latencies": { "request": 14127, "proxy": 3, "kong": 2, … },
  "route": { "name": "pyats-tools-route", … },
  "service": { "name": "pyats-tools", "host": "pyats-mcp", "port": 8080, … },
  "ai": {
    "mcp": {
      "mcp_session_id": "730c63ba3c864d7d8dc447b91bb3c50a",           // ◀
      "audit": [                                     // ◀ the ACL decision
        { "action": "allow", "primitive": "tool",
          "primitive_name": "pyats_run_show_command",
          "consumer": { "name": "netops-viewer", … } }
      ],
      "rpc": [                                       // ◀ one entry per JSON-RPC call
        {
          "id": "3", "method": "tools/call",
          "tool_name": "pyats_run_show_command",
          "latency": 14126, "response_body_size": 415,
          "payload": {                               // because the MCP server has logging.payloads on
            "request":  "{\"method\":\"tools/call\",\"id\":3,\"params\":{\"arguments\":{\"device_name\":\"R1\",\"command\":\"show clock\"},\"name\":\"pyats_run_show_command\"},\"jsonrpc\":\"2.0\"}",
            "response": "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\n  \\\"status\\\": \\\"completed\\\", … \\\"raw_output\\\": \\\"*14:28:56.590 UTC Mon Oct 19 2026\\\"\\n}\"}], … ,\"isError\":false}}"
          }
        }
      ]
    }
  },
  "tries": […], "workspace_name": "default", …
}
```

Things to notice:
- The request and reply are JSON **inside a string**, which is why they're
  full of `\"`.
- A **denied** call has an `audit` entry with `"action": "deny"` and no
  `rpc`, because Kong answered 403 itself. A request **without a token**
  has no `ai` section at all, just `"response": {"status": 401}`.
- When it receives the record, Vector adds `timestamp`, `path` and
  `source_type`. These fields don't come from Kong.

#### ② What Vector sends to Splunk

The `mcp_events` transform turns the record into one flat event per `rpc`
entry. It keeps the fields above, unpacks the tool arguments and the
tool's text output, and adds a `level`. The `splunk` sink wraps it in a HEC
envelope:

```json
{
  "time": 1792420132.861,
  "index": "kong_mcp",
  "sourcetype": "kong:mcp",
  "source": "kong-ai-gateway:pyats-tools",
  "event": {
    "user": "netops-viewer-user",
    "role": "netops-viewer",
    "session": "730c63ba3c864d7d8dc447b91bb3c50a",
    "method": "tools/call",
    "tool": "pyats_run_show_command",
    "rpc_id": "3",
    "action": "allow",
    "status": 200,
    "latency_ms": 14126,
    "arguments": "{\"command\":\"show clock\",\"device_name\":\"R1\"}",
    "request": "{\"method\":\"tools/call\",\"id\":3,\"params\":{\"arguments\":{\"device_name\":\"R1\",\"command\":\"show clock\"},\"name\":\"pyats_run_show_command\"},\"jsonrpc\":\"2.0\"}",
    "response": "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"…\"}],…,\"isError\":false}}",
    "result": "{\n  \"status\": \"completed\",\n  \"device\": \"R1\",\n  \"command\": \"show clock\",\n  \"raw_output\": \"*14:28:56.590 UTC Mon Oct 19 2026\"\n}",
    "is_error": false,
    "error": null,
    "level": "info",
    "client_ip": "192.168.65.1",
    "kong_request_id": "4c351702abff7c630e74a644c17ea369"
  }
}
```

`time` comes from the event's `timestamp`, which is then dropped from the
body. Vector sends events in batches, a few seconds apart.

#### ③ How Splunk stores it

Splunk takes the envelope apart. `time`, `index`, `sourcetype` and `source`
become the event's metadata (`_time`, `index`, `sourcetype`, `source`), and
`event` becomes its raw text, `_raw`: the JSON from ② on one line. Nothing
else is extracted or indexed as a separate field when the event is stored.

#### ④ How it looks in a search

At search time Splunk recognises `_raw` as JSON and extracts every key as a
field. `index=kong_mcp tool="pyats_run_show_command"` returns one row per
event, with `user`, `role`, `action`, `latency_ms`, `arguments`, `result`
and the rest in the field sidebar, and the event shown as collapsible JSON.

- **Numbers stay numbers.** `latency_ms>5000` and `avg(latency_ms)` work
  without conversion.
- **Nested JSON in strings.** `arguments`, `request` and `response` are
  JSON inside a string. Use `| spath input=arguments` to unpack them, for
  example to get `device_name`.
- **Counters and charts** on the dashboard use `stats` and `timechart`.
  **Tables** use `table`. The **event list** shows the stored events as-is.

## Troubleshooting

- **The HEC test (or Vector) gets an error back.** Vector logs the same
  answers at startup (`docker logs vector`), when it checks
  `…/services/collector/health`:

  | Answer | Meaning | Fix |
  |---|---|---|
  | `Invalid token` (code 4) or HTTP 403 | Wrong or deleted `SPLUNK_HEC_TOKEN` | Copy it again from **Settings** → **Data inputs** → **HTTP Event Collector** |
  | `Token disabled` (code 1) or `HEC is disabled` | The token or HEC as a whole is off | Enable it (option B, step 2) |
  | `Incorrect index` (code 7) | The token may not write to `SPLUNK_INDEX`, or the index doesn't exist yet | Add the index to the token's allowed indexes; a new index can take a minute or two |
  | Certificate error | Trial stack with a self-signed certificate | `SPLUNK_HEC_VERIFY_TLS=false` (and `-k` for the curl test) |
  | Connection refused or timeout | Wrong `SPLUNK_HEC_ENDPOINT` | Paid: `https://http-inputs-<stack>.splunkcloud.com`. Trial: `https://<stack>.splunkcloud.com:8088` |
  | Vector exits or complains about the endpoint or token at startup | `SPLUNK_HEC_ENDPOINT` or `SPLUNK_HEC_TOKEN` is empty in `.env` | Fill it in, then `docker compose --profile observability up -d --force-recreate vector` |

- **`setup.sh` answers HTTP 401.** `SPLUNK_TOKEN` is wrong or expired.
  Create a new one ([step 1](#1-gather-what-you-need-from-splunk-cloud)).
  HTTP 403 means your user lacks the `sc_admin` role.
- **Events in Splunk but the dashboard is empty.** The time picker is at
  "last hour". Also check that the index in the dashboard source matches
  `SPLUNK_INDEX`.
- **Nothing reaches Vector.** See the end of
  [step 5 of Run it yourself](run-it-yourself.md#step-5-optional-observe-mcp-tool-use-in-splunk-cloud).

---

[📖 Overview](../README.md) · [🏗️ Architecture](architecture.md) · [🔧 Implementation](implementation.md) · [🚀 Run it yourself](run-it-yourself.md) · **📊 Observability**
