#!/usr/bin/env bash
# Proves the ways around "log in through Keycloak" are closed. Every check
# must PASS; the script exits 1 if any FAILs.
#
#   1. password grant on mcp-client      -> refused (client doesn't exist)
#   2. password grant on claude-code     -> refused (direct grants off)
#   3. password grant on admin-cli (built into every realm) -> refused
#   4. token lifetimes in the kong realm  -> within the limits below
#   5. pyats-mcp on localhost:8081        -> nothing listening
#   6. Kong with no token / garbage / an unsigned (alg=none) token -> 401
#   7. Keycloak admin console not reachable on a non-loopback address
#
# Check 1 needs the realm set up WITHOUT ENABLE_TEST_CLIENT. Checks 6 needs
# Kong running (skipped if it isn't).
#
# Usage: ./keycloak/test-hardening.sh
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -f "$ROOT_DIR/.env" ]; then
  while IFS= read -r line; do
    case "$line" in
      KEYCLOAK_*=*|DEMO_USER_PASSWORD=*)
        name="${line%%=*}"; [ -n "${!name+x}" ] || export "$name=${line#*=}" ;;
    esac
  done < "$ROOT_DIR/.env"
fi
KEYCLOAK_URL="${KEYCLOAK_URL:-http://localhost:8080}"
KEYCLOAK_ADMIN_PASSWORD="${KEYCLOAK_ADMIN_PASSWORD:-admin}"
DEMO_USER_PASSWORD="${DEMO_USER_PASSWORD:-kong}"
MCP_URL="${MCP_URL:-http://localhost:8010/pyats-tools}"
MAX_ACCESS_TOKEN="${MAX_ACCESS_TOKEN:-900}"     # seconds
MAX_SSO_IDLE="${MAX_SSO_IDLE:-3600}"
MAX_SSO_MAX="${MAX_SSO_MAX:-43200}"
TOKEN_URL="$KEYCLOAK_URL/realms/kong/protocol/openid-connect/token"

fail=0
pass() { printf '  PASS  %s\n' "$1"; }
bad()  { printf '  FAIL  %s\n' "$1"; fail=1; }
skip() { printf '  SKIP  %s\n' "$1"; }

# A password grant is closed when no access_token comes back.
password_grant_closed() { # <client_id> <label>
  local resp
  resp=$(curl -s -m 10 "$TOKEN_URL" -d client_id="$1" -d grant_type=password \
    -d username=netops-admin-user --data-urlencode "password=$DEMO_USER_PASSWORD")
  if [ -z "$resp" ]; then bad "$2: no answer from Keycloak at $KEYCLOAK_URL"
  elif jq -e '.access_token' >/dev/null 2>&1 <<<"$resp"; then bad "$2: a token was issued"
  else pass "$2: refused ($(jq -r '.error // "no error field"' <<<"$resp"))"; fi
}

echo "== Password grant (a token with no browser login and no MFA)"
password_grant_closed mcp-client   "mcp-client"
password_grant_closed claude-code  "claude-code"
password_grant_closed admin-cli    "admin-cli in the kong realm"

echo "== Token and session lifetimes"
ADMIN=$(curl -s -m 10 "$KEYCLOAK_URL/realms/master/protocol/openid-connect/token" \
  -d client_id=admin-cli -d username=admin --data-urlencode "password=$KEYCLOAK_ADMIN_PASSWORD" \
  -d grant_type=password | jq -r '.access_token // empty')
if [ -z "$ADMIN" ]; then
  skip "could not get an admin token (KEYCLOAK_ADMIN_PASSWORD?)"
else
  realm=$(curl -s -m 10 "$KEYCLOAK_URL/admin/realms/kong" -H "Authorization: Bearer $ADMIN")
  check_max() { # <jq field> <max> <label>
    local v; v=$(jq -r ".$1 // 0" <<<"$realm")
    if [ "$v" -gt 0 ] && [ "$v" -le "$2" ]; then pass "$3 = ${v}s (max $2s)"; else bad "$3 = ${v}s (max $2s)"; fi
  }
  check_max accessTokenLifespan   "$MAX_ACCESS_TOKEN" "access token lifespan"
  check_max ssoSessionIdleTimeout "$MAX_SSO_IDLE"     "SSO session idle"
  check_max ssoSessionMaxLifespan "$MAX_SSO_MAX"      "SSO session max"
  cc=$(curl -s -m 10 "$KEYCLOAK_URL/admin/realms/kong/clients?clientId=claude-code" -H "Authorization: Bearer $ADMIN" | jq -r '.[0]')
  [ "$(jq -r .directAccessGrantsEnabled <<<"$cc")" = false ] && pass "claude-code: direct access grants off" || bad "claude-code: direct access grants on"
  [ "$(jq -r .implicitFlowEnabled <<<"$cc")" = false ] && pass "claude-code: implicit flow off" || bad "claude-code: implicit flow on"
  open=$(curl -s -m 10 "$KEYCLOAK_URL/admin/realms/kong/clients?max=200" -H "Authorization: Bearer $ADMIN" \
    | jq -r '[.[] | select(.directAccessGrantsEnabled == true) | .clientId] | join(", ")')
  [ -z "$open" ] && pass "no client in the kong realm allows the password grant" || bad "password grant enabled on: $open"
fi

echo "== The login requires Duo (skipped when Duo isn't set up)"
if [ -n "${ADMIN:-}" ]; then
  realm_json=$(curl -s -m 10 "$KEYCLOAK_URL/admin/realms/kong" -H "Authorization: Bearer $ADMIN")
  bf=$(jq -r .browserFlow <<<"$realm_json")
  if [ "$bf" = browser ]; then
    skip "realm uses the stock browser flow (Duo not set up: password only)"
  else
    pass "browser flow is '$bf'"
    ex=$(curl -s -m 10 "$KEYCLOAK_URL/admin/realms/kong/authentication/flows/$bf/executions" -H "Authorization: Bearer $ADMIN")
    [ "$(jq -r '[.[] | select(.providerId == "duo-universal-mfa")][0].requirement' <<<"$ex")" = REQUIRED ] \
      && pass "Duo step is REQUIRED" || bad "Duo step missing or not REQUIRED in '$bf'"
    [ "$(jq -r '[.[] | select(.level == 1 and (.providerId == "auth-username-password-form" or .providerId == "duo-universal-mfa")) | .providerId] | join(",")' <<<"$ex")" = "auth-username-password-form,duo-universal-mfa" ] \
      && pass "Duo comes after the password form" || bad "Duo is not right after the password form"
    # Password reset and self-registration log a user in without the browser flow.
    [ "$(jq -r .resetPasswordAllowed <<<"$realm_json")" = false ] && pass "self-service password reset off" || bad "password reset is on: it logs users in without Duo"
    [ "$(jq -r .registrationAllowed <<<"$realm_json")" = false ] && pass "self-registration off" || bad "self-registration is on"
    jq -e '.attributes // {} | has("duo.secret") | not' >/dev/null <<<"$realm_json" && pass "no Duo secret stored in the realm" || bad "a Duo secret is stored in Keycloak"
  fi
fi

echo "== pyats-mcp is only reachable through Kong"
code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' -X POST http://localhost:8081/mcp 2>/dev/null || true)
if [ "$code" = 000 ] || [ -z "$code" ]; then pass "localhost:8081: nothing listening"; else bad "localhost:8081 answered HTTP $code (debug override still applied?)"; fi

echo "== Kong refuses tokens that did not come from Keycloak"
code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' -X POST "$MCP_URL" -H 'Content-Type: application/json' -d '{}' 2>/dev/null || true)
if [ "$code" = 000 ] || [ -z "$code" ]; then
  skip "Kong not reachable at $MCP_URL"
else
  [ "$code" = 401 ] && pass "no token -> 401" || bad "no token -> HTTP $code"
  mcp_code() { curl -s -m 10 -o /dev/null -w '%{http_code}' -X POST "$MCP_URL" -H "Authorization: Bearer $1" \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'; }
  b64() { printf '%s' "$1" | base64 | tr '+/' '-_' | tr -d '=\n'; }
  code=$(mcp_code "not-a-jwt")
  [ "$code" = 401 ] && pass "garbage token -> 401" || bad "garbage token -> HTTP $code"
  forged="$(b64 '{"alg":"none","typ":"JWT"}').$(b64 '{"iss":"http://localhost:8080/realms/kong","preferred_username":"netops-admin-user","groups":["netops-admin"],"exp":4102444800}')."
  code=$(mcp_code "$forged")
  [ "$code" = 401 ] && pass "unsigned token claiming netops-admin -> 401" || bad "unsigned token -> HTTP $code"
  forged2="$(b64 '{"alg":"HS256","typ":"JWT"}').$(b64 '{"iss":"http://localhost:8080/realms/kong","preferred_username":"netops-admin-user","groups":["netops-admin"],"exp":4102444800}').$(b64 'not-the-signature')"
  code=$(mcp_code "$forged2")
  [ "$code" = 401 ] && pass "badly signed token claiming netops-admin -> 401" || bad "badly signed token -> HTTP $code"
fi

echo "== Keycloak is bound to loopback"
lan_ip=$(ipconfig getifaddr en0 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}' || true)
if [ -z "$lan_ip" ]; then
  skip "no LAN address found"
else
  code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$lan_ip:8080/realms/kong" 2>/dev/null || true)
  if [ "$code" = 000 ] || [ -z "$code" ]; then pass "http://$lan_ip:8080: not reachable"; else bad "http://$lan_ip:8080 answered HTTP $code (published on all interfaces?)"; fi
fi

echo
[ "$fail" = 0 ] && echo "All checks passed." || echo "Some checks FAILED."
exit "$fail"
