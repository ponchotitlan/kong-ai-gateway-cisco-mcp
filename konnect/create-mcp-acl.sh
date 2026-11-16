#!/usr/bin/env bash
# Puts the pyats-tools MCP server behind Keycloak and restricts its config
# tools to admins:
#   - the "pyats-tools" MCP server itself (passthrough listener on
#     /pyats-tools -> http://pyats-mcp:8000/mcp), created if missing
#   - "keycloak-kong" AI Auth Strategy (openid-connect, kong realm). The
#     token's "groups" claim selects the AI Consumer Groups, so a token whose
#     user is in neither Keycloak group is rejected. Users live only in
#     Keycloak (see keycloak/setup.sh); no per-user AI Consumer is needed.
#   - "netops-admin" / "netops-viewer" AI Consumer Groups, named like the
#     Keycloak groups.
#   - access rules on pyats-tools: both groups may connect and use the
#     read-only tools; ADMIN_TOOLS are netops-admin only.
#   - OAuth 2.0 Protected Resource Metadata (RFC 9728) on pyats-tools: an
#     unauthenticated request gets 401 + WWW-Authenticate pointing at
#     /.well-known/oauth-protected-resource/pyats-tools, which names Keycloak
#     as the authorization server. That's what lets Claude Code open the
#     Keycloak login page by itself.
# Safe to re-run: existing strategy/groups are reused and the MCP server
# is rewritten with the same access block.
#
# Usage: ./konnect/create-mcp-acl.sh   (reads PAT and AI_GATEWAY_ID from .env)
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
set -a; . "$ROOT_DIR/.env"; set +a

: "${PAT:?Set PAT in .env}"
: "${AI_GATEWAY_ID:?Set AI_GATEWAY_ID in .env}"
: "${KONNECT_REGION:=eu}"
: "${MCP_SERVER_NAME:=pyats-tools}"
: "${MCP_UPSTREAM_URL:=http://pyats-mcp:8000/mcp}"
: "${OIDC_ISSUER:=http://keycloak:8080/realms/kong}"
# What MCP clients on the laptop see: the MCP URL in .mcp.json and the
# Keycloak realm they sign in at (Kong itself reaches it as keycloak:8080).
: "${MCP_RESOURCE_URL:=http://localhost:8010/$MCP_SERVER_NAME}"
: "${OAUTH_AUTH_SERVER:=http://localhost:8080/realms/kong}"

ADMIN_TOOLS='["pyats_configure_device","pyats_run_linux_command","pyats_run_dynamic_test","pyats_load_external_inventory"]'

API="https://${KONNECT_REGION}.api.konghq.com/v1/ai-gateways/$AI_GATEWAY_ID"
auth=(-H "Authorization: Bearer $PAT" -H "Content-Type: application/json")

find_by_name() {
  curl -s "$API/$1" "${auth[@]}" | jq -r --arg n "$2" '.data[] | select(.name == $n) | .id'
}

echo "Auth strategy 'keycloak-kong'..."
STRATEGY=$(jq -n --arg issuer "$OIDC_ISSUER" '{
  name: "keycloak-kong",
  display_name: "Keycloak (kong realm)",
  type: "openid-connect",
  config: {
    issuer: $issuer,
    auth_methods: ["bearer"],
    cache_tokens_salt: "keycloak-kong-mcp",
    scopes: ["openid"],
    consumer_groups_claim: ["groups"],
    consumer_groups_optional: false,
    credential_claim: ["preferred_username"],
    upstream_headers_claims: ["preferred_username", "groups"],
    upstream_headers_names: ["X-Authenticated-User", "X-Authenticated-Groups"]
  }
}')
STRATEGY_ID=$(find_by_name auth-strategies keycloak-kong)
if [ -z "$STRATEGY_ID" ]; then
  resp=$(curl -s -X POST "$API/auth-strategies" "${auth[@]}" -d "$STRATEGY")
else
  resp=$(curl -s -X PUT "$API/auth-strategies/$STRATEGY_ID" "${auth[@]}" -d "$STRATEGY")
fi
# Stop here on a rejected strategy: the rest would leave Kong expecting
# claims the tokens don't carry.
jq -e '.config.consumer_groups_claim == ["groups"]' >/dev/null <<<"$resp" \
  || { echo "Auth strategy update failed:" >&2; jq . <<<"$resp" >&2; exit 1; }
echo "  maps the groups claim to AI Consumer Groups"

for group in netops-admin netops-viewer; do
  echo "AI Consumer Group '$group'..."
  if [ -z "$(find_by_name consumer-groups "$group")" ]; then
    curl -s -X POST "$API/consumer-groups" "${auth[@]}" \
      -d "$(jq -n --arg g "$group" '{name: $g, display_name: "\($g) (Keycloak group)"}')" \
      | jq -c '{id, name}'
  else
    echo "  already exists"
  fi
done

echo "MCP server '$MCP_SERVER_NAME'..."
MCP_ID=$(find_by_name mcp-servers "$MCP_SERVER_NAME")
if [ -z "$MCP_ID" ]; then
  # Same settings as the server originally created in the Konnect UI.
  MCP_ID=$(curl -s -X POST "$API/mcp-servers" "${auth[@]}" \
    -d "$(jq -n --arg name "$MCP_SERVER_NAME" --arg url "$MCP_UPSTREAM_URL" '{
      name: $name,
      display_name: "pyATS Tools",
      type: "passthrough-listener",
      enabled: true,
      config: {
        url: $url,
        route: {paths: ["/\($name)"]},
        logging: {audits: true, payloads: true}
      }
    }')" | jq -r '.id // empty')
  [ -n "$MCP_ID" ] || { echo "Failed to create MCP server '$MCP_SERVER_NAME'" >&2; exit 1; }
  echo "  created on route /$MCP_SERVER_NAME -> $MCP_UPSTREAM_URL"
else
  echo "  already exists"
fi

echo "Access rules on MCP server '$MCP_SERVER_NAME'..."

# Only PUT is supported, so send the current object back with a new access
# block and tool list. A per-tool ACL replaces the default one entirely.
# The ACL entries name AI Consumer Groups. No server-level "acls":
# consumer_groups_optional: false on the auth strategy already turns away
# tokens whose user is in neither Keycloak group.
curl -s "$API/mcp-servers/$MCP_ID" "${auth[@]}" \
  | jq --argjson admin_tools "$ADMIN_TOOLS" \
       --arg resource "$MCP_RESOURCE_URL" --arg as "$OAUTH_AUTH_SERVER" --arg name "$MCP_SERVER_NAME" '
      del(.id, .created_at, .updated_at, .managed_by)
      | .access = {
          auth_strategies: ["keycloak-kong"],
          acl_attribute_type: "consumer",
          default_tool_acls: {allow: ["netops-admin", "netops-viewer"]},
          metadata: {
            resource: $resource,
            endpoint: "/.well-known/oauth-protected-resource/\($name)",
            authorization_servers: [$as],
            scopes_supported: ["openid"]
          }
        }
      | .tools = [$admin_tools[] | {name: ., access: {acls: {allow: ["netops-admin"]}}}]' \
  | curl -s -X PUT "$API/mcp-servers/$MCP_ID" "${auth[@]}" -d @- \
  | jq -c '{name, acl_attribute_type: .access.acl_attribute_type, prm: .access.metadata.endpoint, admin_only: [.tools[].name], message}'
