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
#   - "mcp-client": a public client allowing the password grant, only for
#     the scripted check keycloak/test-mcp-acl.sh
#   - users "netops-admin-user" (group netops-admin) and "netops-viewer-user"
#     (group netops-viewer), both with password "kong"
# Safe to re-run: objects that already exist are reused, and group and scope
# assignments are (re)applied, so it also upgrades a realm created by the
# earlier mcp_role-attribute version of this script.
#
# Usage: KEYCLOAK_URL=http://localhost:8080 ./keycloak/setup.sh
set -euo pipefail

KEYCLOAK_URL="${KEYCLOAK_URL:-http://localhost:8080}"
CALLBACK_PORT="${CALLBACK_PORT:-33418}"
REALM_URL="$KEYCLOAK_URL/admin/realms/kong"

echo "Get an Admin Token"
TOKEN=$(curl -s "$KEYCLOAK_URL/realms/master/protocol/openid-connect/token" \
  -d "client_id=admin-cli" \
  -d "username=admin" \
  -d "password=admin" \
  -d "grant_type=password" \
  | jq -r .access_token)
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
  -d '{"realm": "kong", "accessTokenLifespan": 3600, "enabled": true}')
[ "$code" = 201 ] && echo "  created" || echo "  already exists"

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

echo "Create the mcp-client Client (password grant, for keycloak/test-mcp-acl.sh)"
post /clients '{
  "clientId": "mcp-client",
  "enabled": true,
  "publicClient": true,
  "standardFlowEnabled": false,
  "directAccessGrantsEnabled": true
}'

for client in claude-code mcp-client; do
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
    "enabled": true,
    "credentials": [{"type": "password", "value": "kong", "temporary": false}]
  }'
  user_id=$(id_of "/users?username=$username&exact=true" '.[]')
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

echo
echo "Done. In Claude Code, run /mcp, pick \"pyats\" and Authenticate - the"
echo "browser opens this Keycloak's login page (netops-admin-user or netops-viewer-user, password kong)."
