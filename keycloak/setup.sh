#!/usr/bin/env bash
# Prepares the local Keycloak for the pyATS MCP demo:
#   - the "kong" realm
#   - groups "netops-admin" and "netops-viewer". Their names match the AI
#     Consumer Groups in Kong (konnect/create-mcp-acl.sh), so group
#     membership here decides which MCP tools a user gets there.
#   - "groups" client scope: puts the user's groups in the access token as
#     a "groups" claim, e.g. "groups": ["netops-viewer"]
#   - "claude-code": the public client Claude Code signs in with - browser
#     login, Authorization Code + PKCE, redirect back to
#     http://localhost:$CALLBACK_PORT/callback (oauth block in .mcp.json)
#   - "mcp-client": a public client allowing the password grant, ONLY when
#     ENABLE_TEST_CLIENT=true (for keycloak/test-mcp-acl.sh and the CLI
#     examples). By default it is removed: a password grant mints a token
#     with just a password, no browser login and no MFA, so it must not
#     exist in a realm people really use.
#   - users "netops-admin-user" (group netops-admin) and "netops-viewer-user"
#     (group netops-viewer), password DEMO_USER_PASSWORD (default "kong")
#   - token and session lifetimes (ACCESS_TOKEN_LIFESPAN, SSO_IDLE, SSO_MAX):
#     short tokens, so removing a user or a group takes effect within minutes
# Safe to re-run: objects that already exist are reused, and group, scope,
# lifetime and password settings are (re)applied, so it also upgrades a realm
# created by an earlier version of this script.
#
# Values come from the environment or .env:
#   KEYCLOAK_URL             default http://localhost:8080
#   KEYCLOAK_ADMIN_PASSWORD  default admin (must match KC_BOOTSTRAP_ADMIN_PASSWORD)
#   DEMO_USER_PASSWORD       default kong
#   ENABLE_TEST_CLIENT       default false
#   ACCESS_TOKEN_LIFESPAN    seconds, default 300
#   SSO_IDLE                 seconds, default 1800
#   SSO_MAX                  seconds, default 36000
#
# Usage: ./keycloak/setup.sh        (ENABLE_TEST_CLIENT=true to allow tests)
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Values already in the environment win over .env.
if [ -f "$ROOT_DIR/.env" ]; then
  while IFS= read -r line; do
    case "$line" in
      KEYCLOAK_*=*|DEMO_USER_PASSWORD=*|ENABLE_TEST_CLIENT=*|ACCESS_TOKEN_LIFESPAN=*|SSO_IDLE=*|SSO_MAX=*|DUO_*=*)
        name="${line%%=*}"
        [ -n "${!name+x}" ] || export "$name=${line#*=}" ;;
    esac
  done < "$ROOT_DIR/.env"
fi

KEYCLOAK_URL="${KEYCLOAK_URL:-http://localhost:8080}"
KEYCLOAK_ADMIN_PASSWORD="${KEYCLOAK_ADMIN_PASSWORD:-admin}"
DEMO_USER_PASSWORD="${DEMO_USER_PASSWORD:-kong}"
ENABLE_TEST_CLIENT="${ENABLE_TEST_CLIENT:-false}"
ACCESS_TOKEN_LIFESPAN="${ACCESS_TOKEN_LIFESPAN:-300}"
SSO_IDLE="${SSO_IDLE:-1800}"
SSO_MAX="${SSO_MAX:-36000}"
CALLBACK_PORT="${CALLBACK_PORT:-33418}"
REALM_URL="$KEYCLOAK_URL/admin/realms/kong"

[ "$KEYCLOAK_ADMIN_PASSWORD" != admin ] || echo "WARNING: Keycloak admin password is the default 'admin'. Set KEYCLOAK_ADMIN_PASSWORD in .env (before the first Keycloak start)." >&2
[ "$DEMO_USER_PASSWORD" != kong ] || echo "WARNING: demo users use the default password 'kong'. Set DEMO_USER_PASSWORD in .env." >&2

echo "Get an Admin Token"
TOKEN=$(curl -s "$KEYCLOAK_URL/realms/master/protocol/openid-connect/token" \
  -d "client_id=admin-cli" \
  -d "username=admin" \
  --data-urlencode "password=$KEYCLOAK_ADMIN_PASSWORD" \
  -d "grant_type=password" \
  | jq -r .access_token)
[ -n "$TOKEN" ] && [ "$TOKEN" != null ] || { echo "Could not get a Keycloak admin token. Is Keycloak up, and is KEYCLOAK_ADMIN_PASSWORD right?" >&2; exit 1; }
auth=(-H "Authorization: Bearer $TOKEN")
json=(-H "Content-Type: application/json")

# post <path> <json>: create, ignoring 409 Conflict for existing objects.
post() {
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$REALM_URL$1" "${auth[@]}" "${json[@]}" -d "$2")
  case "$code" in
    201|204) echo "  created" ;;
    409) echo "  already exists" ;;
    *) echo "  failed: HTTP $code" >&2; exit 1 ;;
  esac
}

# id_of <path> <jq filter>: id of the first object the filter selects.
id_of() {
  curl -s "$REALM_URL$1" "${auth[@]}" | jq -r "[$2][0].id // empty"
}

echo "Create the kong Realm"
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$KEYCLOAK_URL/admin/realms" "${auth[@]}" "${json[@]}" \
  -d '{"realm": "kong", "enabled": true}')
[ "$code" = 201 ] && echo "  created" || echo "  already exists"

echo "Set the token and session lifetimes (access ${ACCESS_TOKEN_LIFESPAN}s, SSO idle ${SSO_IDLE}s, SSO max ${SSO_MAX}s)"
code=$(curl -s -o /dev/null -w '%{http_code}' -X PUT "$REALM_URL" "${auth[@]}" "${json[@]}" \
  -d "{\"accessTokenLifespan\": $ACCESS_TOKEN_LIFESPAN, \"ssoSessionIdleTimeout\": $SSO_IDLE, \"ssoSessionMaxLifespan\": $SSO_MAX}")
[ "$code" = 204 ] || { echo "  failed: HTTP $code" >&2; exit 1; }

echo "Create the groups Client Scope (groups claim in access tokens)"
post /client-scopes '{
  "name": "groups",
  "description": "Group membership, mapped to Kong AI Consumer Groups",
  "protocol": "openid-connect",
  "attributes": {"include.in.token.scope": "false", "display.on.consent.screen": "false"},
  "protocolMappers": [{
    "name": "groups",
    "protocol": "openid-connect",
    "protocolMapper": "oidc-group-membership-mapper",
    "config": {
      "claim.name": "groups",
      "full.path": "false",
      "access.token.claim": "true",
      "id.token.claim": "false",
      "userinfo.token.claim": "false",
      "introspection.token.claim": "true"
    }
  }]
}'
GROUPS_SCOPE_ID=$(id_of /client-scopes '.[] | select(.name == "groups")')

echo "Create the claude-code Client (browser login, Authorization Code + PKCE)"
post /clients '{
  "clientId": "claude-code",
  "name": "Claude Code",
  "description": "MCP client: Claude Code signs in here when it connects to the pyats MCP server",
  "enabled": true,
  "publicClient": true,
  "standardFlowEnabled": true,
  "directAccessGrantsEnabled": false,
  "implicitFlowEnabled": false,
  "serviceAccountsEnabled": false,
  "redirectUris": ["http://localhost:'"$CALLBACK_PORT"'/callback"],
  "webOrigins": [],
  "attributes": {"pkce.code.challenge.method": "S256", "post.logout.redirect.uris": "+"}
}'

# A realm set up by an earlier version may have these on: turn them off.
cc_id=$(id_of "/clients?clientId=claude-code" '.[]')
curl -s "$REALM_URL/clients/$cc_id" "${auth[@]}" \
  | jq '.directAccessGrantsEnabled = false | .implicitFlowEnabled = false' \
  | curl -s -o /dev/null -X PUT "$REALM_URL/clients/$cc_id" "${auth[@]}" "${json[@]}" -d @-

clients=(claude-code)
mc_id=$(id_of "/clients?clientId=mcp-client" '.[]')
if [ "$ENABLE_TEST_CLIENT" = true ]; then
  echo "Create the mcp-client Client (password grant, TEST ONLY: bypasses the browser login)"
  post /clients '{
    "clientId": "mcp-client",
    "enabled": true,
    "publicClient": true,
    "standardFlowEnabled": false,
    "directAccessGrantsEnabled": true
  }'
  clients+=(mcp-client)
elif [ -n "$mc_id" ]; then
  echo "Remove the mcp-client Client (password grant; ENABLE_TEST_CLIENT is not true)"
  curl -s -o /dev/null -X DELETE "$REALM_URL/clients/$mc_id" "${auth[@]}"
else
  echo "No mcp-client (password grant) - good; set ENABLE_TEST_CLIENT=true only to run the scripted tests"
fi

# Keycloak ships built-in clients that allow the password grant too (admin-cli
# exists in every realm). Turn it off on every client except mcp-client, and
# only when the test client was asked for.
echo "Turn off the password grant on every other client"
while IFS=$'\t' read -r cid cname; do
  [ "$cname" = mcp-client ] && [ "$ENABLE_TEST_CLIENT" = true ] && continue
  echo "  $cname"
  curl -s "$REALM_URL/clients/$cid" "${auth[@]}" \
    | jq '.directAccessGrantsEnabled = false' \
    | curl -s -o /dev/null -X PUT "$REALM_URL/clients/$cid" "${auth[@]}" "${json[@]}" -d @-
done < <(curl -s "$REALM_URL/clients?max=200" "${auth[@]}" | jq -r '.[] | select(.directAccessGrantsEnabled == true) | [.id, .clientId] | @tsv')

for client in "${clients[@]}"; do
  echo "Add the groups scope to $client"
  client_id=$(id_of "/clients?clientId=$client" '.[]')
  curl -s -X PUT "$REALM_URL/clients/$client_id/default-client-scopes/$GROUPS_SCOPE_ID" "${auth[@]}"
  # Drop the mcp_role mapper the earlier version of this script created:
  # groups are now the only thing Kong reads.
  mapper_id=$(id_of "/clients/$client_id/protocol-mappers/models" '.[] | select(.name == "mcp_role")')
  [ -z "$mapper_id" ] || curl -s -X DELETE "$REALM_URL/clients/$client_id/protocol-mappers/models/$mapper_id" "${auth[@]}"
done

for group in netops-admin netops-viewer; do
  echo "Create the $group Group"
  post /groups '{"name": "'"$group"'"}'
done

# create_user <username> <group>: creates the user if missing and makes them
# a member of exactly that one demo group.
create_user() {
  local username=$1 group=$2 user_id group_id other
  echo "Create the $username User ($group)"
  post /users '{
    "username": "'"$username"'",
    "email": "'"$username"'@example.com",
    "firstName": "'"$username"'",
    "lastName": "Demo",
    "emailVerified": true,
    "enabled": true
  }'
  user_id=$(id_of "/users?username=$username&exact=true" '.[]')
  # Set the password (jq escapes it), also on re-runs so changing
  # DEMO_USER_PASSWORD takes effect.
  curl -s -o /dev/null -X PUT "$REALM_URL/users/$user_id/reset-password" "${auth[@]}" "${json[@]}" \
    -d "$(jq -n --arg p "$DEMO_USER_PASSWORD" '{type: "password", value: $p, temporary: false}')"
  for other in netops-admin netops-viewer; do
    group_id=$(id_of "/groups?search=$other&exact=true" ".[] | select(.name == \"$other\")")
    if [ "$other" = "$group" ]; then
      curl -s -X PUT "$REALM_URL/users/$user_id/groups/$group_id" "${auth[@]}"
    else
      curl -s -X DELETE "$REALM_URL/users/$user_id/groups/$group_id" "${auth[@]}"
    fi
  done
}

create_user netops-admin-user netops-admin
create_user netops-viewer-user netops-viewer

if [ -n "${DUO_CLIENT_ID:-}" ] && [ -n "${DUO_CLIENT_SECRET:-}" ] && [ -n "${DUO_API_HOST:-}" ]; then
  echo
  echo "Duo settings found: adding Duo to the login (keycloak/setup-duo.sh)"
  KEYCLOAK_URL="$KEYCLOAK_URL" KEYCLOAK_ADMIN_PASSWORD="$KEYCLOAK_ADMIN_PASSWORD" \
    ENABLE_TEST_CLIENT="$ENABLE_TEST_CLIENT" "$ROOT_DIR/keycloak/setup-duo.sh"
else
  echo
  echo "No DUO_* settings in .env: the login is password only. Add them and re-run to enable Duo (docs/duo.md)."
fi

echo
echo "Done. In Claude Code, run /mcp, pick \"pyats\" and Authenticate - the"
echo "browser opens this Keycloak's login page (netops-admin-user or netops-viewer-user, password from DEMO_USER_PASSWORD)."
