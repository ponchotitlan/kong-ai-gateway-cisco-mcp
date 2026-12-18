#!/usr/bin/env bash
# Proves Kong refuses a validly signed Keycloak token that lacks the Duo proof,
# and accepts one that has it. Unattended, using the password-grant test client:
#
#   ENABLE_TEST_CLIENT=true ./keycloak/setup.sh     # creates mcp-client
#   ./duo/tests/test-duo-kong.sh
#   ./keycloak/setup.sh                             # removes mcp-client again
#
# Token A: signed by Keycloak, user in netops-admin, amr contains "duo" -> accepted
# Token B: signed by Keycloak, user in netops-admin, NO amr claim       -> refused
# (B is what a token from any path that skipped the Duo step looks like.)
# The script removes the test client's amr mapper for B and puts it back after.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if [ -f "$ROOT_DIR/.env" ]; then
  while IFS= read -r line; do
    case "$line" in KEYCLOAK_*=*|DEMO_USER_PASSWORD=*) name="${line%%=*}"; [ -n "${!name+x}" ] || export "$name=${line#*=}" ;; esac
  done < "$ROOT_DIR/.env"
fi
KEYCLOAK_URL="${KEYCLOAK_URL:-http://localhost:8080}"
KEYCLOAK_ADMIN_PASSWORD="${KEYCLOAK_ADMIN_PASSWORD:-admin}"
DEMO_USER_PASSWORD="${DEMO_USER_PASSWORD:-kong}"
MCP_URL="${MCP_URL:-http://localhost:8010/pyats-tools}"
REALM_URL="$KEYCLOAK_URL/admin/realms/kong"
fail=0
pass() { printf '  PASS  %s\n' "$1"; }
bad()  { printf '  FAIL  %s\n' "$1"; fail=1; }

ADMIN=$(curl -s "$KEYCLOAK_URL/realms/master/protocol/openid-connect/token" -d client_id=admin-cli -d username=admin \
  --data-urlencode "password=$KEYCLOAK_ADMIN_PASSWORD" -d grant_type=password | jq -r '.access_token // empty')
[ -n "$ADMIN" ] || { echo "No Keycloak admin token" >&2; exit 2; }
auth=(-H "Authorization: Bearer $ADMIN")
mc=$(curl -s "$REALM_URL/clients?clientId=mcp-client" "${auth[@]}" | jq -r '.[0].id // empty')
[ -n "$mc" ] || { echo "mcp-client does not exist. Run: ENABLE_TEST_CLIENT=true ./keycloak/setup.sh" >&2; exit 2; }
mappers() { curl -s "$REALM_URL/clients/$mc/protocol-mappers/models" "${auth[@]}"; }
restore() { ENABLE_TEST_CLIENT=true "$ROOT_DIR/keycloak/setup-duo.sh" >/dev/null 2>&1; }
trap restore EXIT

token() {
  curl -s "$KEYCLOAK_URL/realms/kong/protocol/openid-connect/token" -d client_id=mcp-client -d grant_type=password \
    -d username=netops-admin-user --data-urlencode "password=$DEMO_USER_PASSWORD" | jq -r '.access_token // empty'
}
claims() { cut -d. -f2 <<<"$1" | tr '_-' '/+' | { p=$(cat); while [ $(( ${#p} % 4 )) -ne 0 ]; do p="$p="; done; base64 -d <<<"$p" 2>/dev/null; }; }
initialize() { curl -s -m 15 -o /dev/null -w '%{http_code}' -X POST "$MCP_URL" -H "Authorization: Bearer $1" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"duo-test","version":"0"}}}'; }

echo "== Token A: groups + amr=duo"
restore
A=$(token); [ -n "$A" ] || { echo "no token (is the password right?)" >&2; exit 2; }
echo "  claims: $(claims "$A" | jq -c '{user: .preferred_username, groups, amr}')"
code=$(initialize "$A")
# 401/403 = Kong's own refusal. Anything else (200, or 5xx from the upstream
# MCP server) means the token got through Kong's authentication.
case "$code" in
  401|403) bad "Kong refused it (HTTP $code)" ;;
  200) pass "Kong accepted it (HTTP 200)" ;;
  *) pass "Kong accepted it; the upstream MCP server answered HTTP $code" ;;
esac

echo "== Token B: valid signature, netops-admin, NO amr"
for id in $(mappers | jq -r '.[] | select(.name | startswith("amr-test-only")) | .id'); do
  curl -s -o /dev/null -X DELETE "$REALM_URL/clients/$mc/protocol-mappers/models/$id" "${auth[@]}"
done
B=$(token)
echo "  claims: $(claims "$B" | jq -c '{user: .preferred_username, groups, amr: (.amr // "absent")}')"
code=$(initialize "$B")
case "$code" in 401|403) pass "Kong refused it (HTTP $code)" ;; *) bad "Kong answered HTTP $code (expected 401/403)" ;; esac

echo "== Token C: amr present but without duo"
curl -s -o /dev/null -X POST "$REALM_URL/clients/$mc/protocol-mappers/models" "${auth[@]}" -H 'Content-Type: application/json' -d '{"name":"amr-test-only","protocol":"openid-connect","protocolMapper":"oidc-hardcoded-claim-mapper","config":{"claim.name":"amr","claim.value":"[\"pwd\"]","jsonType.label":"JSON","access.token.claim":"true","id.token.claim":"false","introspection.token.claim":"true","userinfo.token.claim":"false"}}'
C=$(token)
echo "  claims: $(claims "$C" | jq -c '{user: .preferred_username, groups, amr}')"
code=$(initialize "$C")
case "$code" in 401|403) pass "Kong refused it (HTTP $code)" ;; *) bad "Kong answered HTTP $code (expected 401/403)" ;; esac

echo
[ "$fail" = 0 ] && echo "Passed: Kong only accepts tokens that carry the Duo proof." || echo "FAILED."
exit "$fail"
