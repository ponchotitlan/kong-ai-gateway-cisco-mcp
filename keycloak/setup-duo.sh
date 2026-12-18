#!/usr/bin/env bash
# Makes Duo part of the Keycloak login (run by keycloak/setup.sh when the Duo
# settings are in .env; safe to run on its own and to re-run):
#   - "browser-duo" authentication flow: a copy of the stock browser flow with
#     "Duo Universal Prompt (MFA)" as a REQUIRED step right after the password
#     form. It is bound as the realm's browser flow, so every browser login,
#     Claude Code's included, is password + Duo.
#   - "duo-mfa" client scope with a mapper that turns the session note the Duo
#     authenticator sets (and nothing else sets) into the token claim
#     "amr": ["pwd","duo"]. Kong requires amr to contain "duo".
#   - the scope is a default scope of the claude-code client.
#   - ENABLE_TEST_CLIENT=true only: the test client mcp-client has no browser
#     and so no Duo. It gets a hard-coded amr claim (and amr_test_only=true so
#     Splunk can flag it) so keycloak/test-mcp-acl.sh can run unattended.
#     THAT IS A DUO BYPASS: use it only while testing, then re-run
#     keycloak/setup.sh without it, which removes the client.
#   - realm sessions are ended the first time this changes the login, so no
#     one keeps an old single-sign-on session that skipped Duo.
#
# The Duo secrets are NOT stored in Keycloak: the authenticator reads
# DUO_CLIENT_ID / DUO_CLIENT_SECRET / DUO_API_HOST from the Keycloak container's
# environment (docker-compose.yml, values from .env).
#
# Usage: ./keycloak/setup-duo.sh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -f "$ROOT_DIR/.env" ]; then
  while IFS= read -r line; do
    case "$line" in
      KEYCLOAK_*=*|ENABLE_TEST_CLIENT=*|DUO_*=*)
        name="${line%%=*}"
        [ -n "${!name+x}" ] || export "$name=${line#*=}" ;;
    esac
  done < "$ROOT_DIR/.env"
fi
KEYCLOAK_URL="${KEYCLOAK_URL:-http://localhost:8080}"
KEYCLOAK_ADMIN_PASSWORD="${KEYCLOAK_ADMIN_PASSWORD:-admin}"
ENABLE_TEST_CLIENT="${ENABLE_TEST_CLIENT:-false}"
REALM_URL="$KEYCLOAK_URL/admin/realms/kong"
FLOW=browser-duo
PROVIDER=duo-universal-mfa

for v in DUO_CLIENT_ID DUO_CLIENT_SECRET DUO_API_HOST; do
  [ -n "${!v:-}" ] || { echo "$v is empty. Put the Duo Web SDK application values in .env first (docs/duo.md)." >&2; exit 1; }
done

TOKEN=$(curl -s "$KEYCLOAK_URL/realms/master/protocol/openid-connect/token" \
  -d client_id=admin-cli -d username=admin --data-urlencode "password=$KEYCLOAK_ADMIN_PASSWORD" \
  -d grant_type=password | jq -r '.access_token // empty')
[ -n "$TOKEN" ] || { echo "Could not get a Keycloak admin token (is Keycloak up? KEYCLOAK_ADMIN_PASSWORD?)" >&2; exit 1; }
auth=(-H "Authorization: Bearer $TOKEN")
json=(-H "Content-Type: application/json")
changed=false

# The Keycloak container must have the Duo values, or the step refuses every login.
echo "Check the Keycloak image has the Duo authenticator"
curl -s "$KEYCLOAK_URL/admin/serverinfo" "${auth[@]}" \
  | jq -e --arg p "$PROVIDER" '.providers.authenticator.providers | has($p)' >/dev/null \
  || { echo "  provider $PROVIDER not found. Rebuild and restart: docker compose build keycloak && docker compose up -d keycloak" >&2; exit 1; }
if ! docker exec keycloak sh -c 'test -n "$DUO_CLIENT_ID" && test -n "$DUO_CLIENT_SECRET" && test -n "$DUO_API_HOST"' 2>/dev/null; then
  echo "  WARNING: the keycloak container has no DUO_* values (or docker is not available here)." >&2
  echo "  Recreate it after editing .env: docker compose up -d --force-recreate keycloak" >&2
fi

echo "Authentication flow '$FLOW' (copy of the browser flow)"
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$REALM_URL/authentication/flows/browser/copy" "${auth[@]}" "${json[@]}" -d "{\"newName\": \"$FLOW\"}")
case "$code" in 201) echo "  created"; changed=true ;; 409) echo "  already exists" ;; *) echo "  failed: HTTP $code" >&2; exit 1 ;; esac

executions() { curl -s "$REALM_URL/authentication/flows/$FLOW/executions" "${auth[@]}"; }

echo "Duo step in the '$FLOW forms' subflow"
if [ "$(executions | jq --arg p "$PROVIDER" '[.[] | select(.providerId == $p)] | length')" = 0 ]; then
  forms=$(executions | jq -r '[.[] | select(.level == 0 and .authenticationFlow == true and (.displayName | endswith("forms")))][0].displayName')
  [ -n "$forms" ] && [ "$forms" != null ] || { echo "  could not find the forms subflow" >&2; exit 1; }
  code=$(curl -s -o /dev/null -w '%{http_code}' -X POST \
    "$REALM_URL/authentication/flows/$(jq -rn --arg f "$forms" '$f|@uri')/executions/execution" \
    "${auth[@]}" "${json[@]}" -d "{\"provider\": \"$PROVIDER\"}")
  [ "$code" = 201 ] || { echo "  failed to add the step: HTTP $code" >&2; exit 1; }
  echo "  added"; changed=true
else
  echo "  already there"
fi

# REQUIRED, and nothing optional about it.
exec_json=$(executions | jq -c --arg p "$PROVIDER" '[.[] | select(.providerId == $p)][0]')
if [ "$(jq -r .requirement <<<"$exec_json")" != REQUIRED ]; then
  curl -s -o /dev/null -X PUT "$REALM_URL/authentication/flows/$FLOW/executions" "${auth[@]}" "${json[@]}" \
    -d "$(jq -c '.requirement = "REQUIRED"' <<<"$exec_json")"
  echo "  set to REQUIRED"; changed=true
fi
# Order matters: Duo must come after the password form, never before it.
order=$(executions | jq -r '[.[] | select(.level == 1 and (.providerId == "auth-username-password-form" or .providerId == "'"$PROVIDER"'")) | .providerId] | join(",")')
[ "$order" = "auth-username-password-form,$PROVIDER" ] || { echo "  unexpected order: $order" >&2; exit 1; }

echo "Bind '$FLOW' as the realm's browser flow"
if [ "$(curl -s "$REALM_URL" "${auth[@]}" | jq -r .browserFlow)" != "$FLOW" ]; then
  code=$(curl -s -o /dev/null -w '%{http_code}' -X PUT "$REALM_URL" "${auth[@]}" "${json[@]}" -d "{\"browserFlow\": \"$FLOW\"}")
  [ "$code" = 204 ] || { echo "  failed: HTTP $code" >&2; exit 1; }
  echo "  bound"; changed=true
else
  echo "  already bound"
fi
# Self-service password reset and registration log a user in WITHOUT the
# browser flow, which would skip Duo.
curl -s -o /dev/null -X PUT "$REALM_URL" "${auth[@]}" "${json[@]}" \
  -d '{"resetPasswordAllowed": false, "registrationAllowed": false, "rememberMe": false}'

echo "Client scope 'duo-mfa' (amr claim from the Duo session note)"
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$REALM_URL/client-scopes" "${auth[@]}" "${json[@]}" -d '{
  "name": "duo-mfa",
  "description": "amr claim: set only after the Duo step succeeded in this session",
  "protocol": "openid-connect",
  "attributes": {"include.in.token.scope": "false", "display.on.consent.screen": "false"},
  "protocolMappers": [{
    "name": "amr-from-duo-session-note",
    "protocol": "openid-connect",
    "protocolMapper": "oidc-usersessionmodel-note-mapper",
    "config": {
      "user.session.note": "duo_amr",
      "claim.name": "amr",
      "jsonType.label": "JSON",
      "access.token.claim": "true",
      "id.token.claim": "true",
      "introspection.token.claim": "true",
      "userinfo.token.claim": "false"
    }
  }]
}')
case "$code" in 201) echo "  created" ;; 409) echo "  already exists" ;; *) echo "  failed: HTTP $code" >&2; exit 1 ;; esac
scope_id=$(curl -s "$REALM_URL/client-scopes" "${auth[@]}" | jq -r '[.[] | select(.name == "duo-mfa")][0].id')

client_id_of() { curl -s "$REALM_URL/clients?clientId=$1" "${auth[@]}" | jq -r '.[0].id // empty'; }
cc=$(client_id_of claude-code)
[ -n "$cc" ] || { echo "claude-code client missing: run keycloak/setup.sh first" >&2; exit 1; }
curl -s -o /dev/null -X PUT "$REALM_URL/clients/$cc/default-client-scopes/$scope_id" "${auth[@]}"
echo "  default scope of claude-code"

mc=$(client_id_of mcp-client)
if [ -n "$mc" ]; then
  if [ "$ENABLE_TEST_CLIENT" = true ]; then
    echo "mcp-client: hard-coded amr claim (TEST ONLY - this is a Duo bypass, remove with keycloak/setup.sh)"
    # Recreate (not "create if missing"), so the values here are the truth.
    for id in $(curl -s "$REALM_URL/clients/$mc/protocol-mappers/models" "${auth[@]}" | jq -r '.[] | select(.name | startswith("amr-test-only")) | .id'); do
      curl -s -o /dev/null -X DELETE "$REALM_URL/clients/$mc/protocol-mappers/models/$id" "${auth[@]}"
    done
    for m in \
      '{"name":"amr-test-only","protocol":"openid-connect","protocolMapper":"oidc-hardcoded-claim-mapper","config":{"claim.name":"amr","claim.value":"[\"pwd\",\"duo\"]","jsonType.label":"JSON","access.token.claim":"true","id.token.claim":"false","introspection.token.claim":"true","userinfo.token.claim":"false"}}' \
      '{"name":"amr-test-only-flag","protocol":"openid-connect","protocolMapper":"oidc-hardcoded-claim-mapper","config":{"claim.name":"amr_test_only","claim.value":"true","jsonType.label":"boolean","access.token.claim":"true","id.token.claim":"false","introspection.token.claim":"true","userinfo.token.claim":"false"}}'; do
      curl -s -o /dev/null -X POST "$REALM_URL/clients/$mc/protocol-mappers/models" "${auth[@]}" "${json[@]}" -d "$m"
    done
  fi
fi

if [ "$changed" = true ]; then
  echo "End all realm sessions (so no old single-sign-on session skips Duo)"
  curl -s -o /dev/null -X POST "$REALM_URL/logout-all" "${auth[@]}"
fi

echo
echo "Done. Browser logins now go: username + password, then the Duo prompt."
echo "Duo usernames must equal the Keycloak usernames (netops-admin-user, netops-viewer-user)."
echo "Next: ./konnect/create-mcp-acl.sh makes Kong require the Duo proof, then in Claude Code:"
echo "  claude mcp logout pyats; claude mcp login pyats"
