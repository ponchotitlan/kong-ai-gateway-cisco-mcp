#!/usr/bin/env bash
# Exercises the pyats-tools MCP ACLs through Kong as each demo user:
#   1. no token                       -> 401 + WWW-Authenticate pointing at
#                                        the Protected Resource Metadata,
#                                        which names Keycloak (what Claude
#                                        Code follows to open the login page)
#   2. tools/list per user            -> only the tools that user may see
#   3. raw tools/call of a config tool -> 403 for the viewer, allowed for admin
# The tools/call sends an empty config, so even the admin call doesn't change
# anything on the device. It is a gated tool: with the real Duo guard the admin
# call is skipped (it would send a push) unless SEND_PUSH=true.
# Tokens come from the password grant on mcp-client so this runs unattended; Claude Code gets the same groups claim through
# the browser login on the claude-code client.
#
# The password grant is a way around the browser login, so mcp-client only
# exists when the realm was set up with ENABLE_TEST_CLIENT=true:
#   ENABLE_TEST_CLIENT=true ./keycloak/setup.sh
#   ./keycloak/test-mcp-acl.sh
#   ./keycloak/setup.sh        # removes mcp-client again
#
# Usage: ./keycloak/test-mcp-acl.sh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -f "$ROOT_DIR/.env" ]; then
  while IFS= read -r line; do
    case "$line" in
      DEMO_USER_PASSWORD=*) [ -n "${DEMO_USER_PASSWORD+x}" ] || export "$line" ;;
    esac
  done < "$ROOT_DIR/.env"
fi
KEYCLOAK_URL="${KEYCLOAK_URL:-http://localhost:8080}"
MCP_URL="${MCP_URL:-http://localhost:8010/pyats-tools}"
DEMO_USER_PASSWORD="${DEMO_USER_PASSWORD:-kong}"

token() {
  local t
  t=$(curl -s "$KEYCLOAK_URL/realms/kong/protocol/openid-connect/token" \
    -d client_id=mcp-client -d grant_type=password \
    -d username="$1" --data-urlencode "password=$DEMO_USER_PASSWORD" | jq -r '.access_token // empty')
  [ -n "$t" ] || { echo "No token for $1. Run: ENABLE_TEST_CLIENT=true ./keycloak/setup.sh (and check DEMO_USER_PASSWORD)" >&2; exit 1; }
  echo "$t"
}

# mcp <token> <session-id> <json-rpc body> -> prints "HTTP_CODE<TAB>SESSION<TAB>BODY"
mcp() {
  local hdrs body
  hdrs=$(mktemp)
  body=$(curl -s -D "$hdrs" -X POST "$MCP_URL" \
    -H "Authorization: Bearer $1" \
    ${2:+-H "Mcp-Session-Id: $2"} \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -d "$3")
  local code session
  code=$(head -1 "$hdrs" | awk '{print $2}')
  session=$(grep -i '^mcp-session-id:' "$hdrs" | awk '{print $2}' | tr -d '\r' || true)
  rm -f "$hdrs"
  # Streamable HTTP answers as SSE ("data: {json}") or, in newer servers, as
  # plain JSON. Keep only the JSON payload either way.
  case "$body" in
    "{"*|"["*) payload="$body" ;;
    *) payload=$(sed -n 's/^data: //p' <<<"$body" | tail -1) ;;
  esac
  printf '%s\t%s\t%s\n' "$code" "$session" "$(tr -d '\n\r' <<<"$payload")"
}

open_session() {
  local out session
  out=$(mcp "$1" "" '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"acl-test","version":"0"}}}')
  session=$(cut -f2 <<<"$out")
  mcp "$1" "$session" '{"jsonrpc":"2.0","method":"notifications/initialized"}' >/dev/null
  echo "$session"
}

echo "== No token"
hdrs=$(curl -s -o /dev/null -D - -X POST "$MCP_URL" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -d '{}')
echo "initialize -> HTTP $(head -1 <<<"$hdrs" | awk '{print $2}')"
challenge=$(grep -i '^www-authenticate:' <<<"$hdrs" | cut -d' ' -f2- | tr -d '\r' || true)
echo "WWW-Authenticate: ${challenge:-<missing - access.metadata not applied?>}"
prm=$(sed -n 's/.*resource_metadata="\([^"]*\)".*/\1/p' <<<"$challenge")
if [ -n "$prm" ]; then
  echo "Protected Resource Metadata ($prm):"
  curl -s "$prm" | jq -c '{resource, authorization_servers, scopes_supported}'
fi

for user in netops-viewer-user netops-admin-user; do
  echo
  echo "== $user"
  t=$(token "$user")
  cut -d. -f2 <<<"$t" | tr '_-' '/+' | { p=$(cat); while [ $(( ${#p} % 4 )) -ne 0 ]; do p="$p="; done; base64 -d <<<"$p"; } \
    | jq -r '"token: \(.preferred_username), groups \(.groups // [] | join(","))"'
  s=$(open_session "$t")

  out=$(mcp "$t" "$s" '{"jsonrpc":"2.0","id":2,"method":"tools/list"}')
  echo "tools/list -> HTTP $(cut -f1 <<<"$out")"
  cut -f3- <<<"$out" | jq -r '.result.tools[].name' | sort | sed 's/^/  - /'

  # pyats_configure_device needs a Duo push (cisco-guard). The viewer is refused
  # by Kong before the guard sees it; for the admin it would send a REAL push.
  if [ "$user" = netops-admin-user ] && [ "${SEND_PUSH:-false}" != true ] \
     && [ "$(docker logs cisco-guard 2>&1 | grep '"event": "start"' | tail -1 | jq -r .duo_mode 2>/dev/null)" = duo ]; then
    echo "tools/call pyats_configure_device -> skipped: the guard would send a real Duo push (SEND_PUSH=true to allow, or GUARD_DUO_MODE=mock)"
    continue
  fi
  out=$(mcp "$t" "$s" '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"pyats_configure_device","arguments":{"device_name":"R1","config_commands":""}}}')
  echo "tools/call pyats_configure_device -> HTTP $(cut -f1 <<<"$out")"
done
