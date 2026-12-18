#!/usr/bin/env bash
# Unattended proof that a correct password is NOT enough to get a token.
# Drives the Authorization Code + PKCE login of the claude-code client with
# curl: opens the login page, posts a valid username and password, then looks
# at where Keycloak sends the browser next.
#
#   PASS  -> redirected to the Duo prompt (api-*.duosecurity.com)
#   FAIL  -> redirected back to the client with a code (no Duo step ran)
#
# It never completes Duo: no push is sent to a phone (it loads Duo's page but
# chooses no device) and no token is issued.
# The real, interactive login (approve the push) is duo/tests/login.sh.
#
# ASK_DUO=true also loads Duo's prompt page to check Duo accepts the request.
# That is an automated hit on a real user's Duo prompt and can trigger Duo's
# risk-based step-up for that user, so use it with a throwaway Duo user.
#
# Usage: ./duo/tests/test-duo-gate.sh [username]      (default netops-admin-user)
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if [ -f "$ROOT_DIR/.env" ]; then
  while IFS= read -r line; do
    case "$line" in KEYCLOAK_*=*|DEMO_USER_PASSWORD=*|DUO_API_HOST=*) name="${line%%=*}"; [ -n "${!name+x}" ] || export "$name=${line#*=}" ;; esac
  done < "$ROOT_DIR/.env"
fi
KEYCLOAK_URL="${KEYCLOAK_URL:-http://localhost:8080}"
DEMO_USER_PASSWORD="${DEMO_USER_PASSWORD:-kong}"
USER_NAME="${1:-netops-admin-user}"
REDIRECT="http://localhost:33418/callback"
DUO_HOST="${DUO_API_HOST#https://}"; DUO_HOST="${DUO_HOST%/}"

jar=$(mktemp); page=$(mktemp); trap 'rm -f "$jar" "$page"' EXIT
fail=0
pass() { printf '  PASS  %s\n' "$1"; }
bad()  { printf '  FAIL  %s\n' "$1"; fail=1; }

echo "== Login as $USER_NAME with the right password"
verifier=$(openssl rand -base64 48 | tr '+/' '-_' | tr -d '=\n')
challenge=$(printf '%s' "$verifier" | openssl dgst -sha256 -binary | base64 | tr '+/' '-_' | tr -d '=\n')
state=$(openssl rand -hex 8)
curl -s -c "$jar" -b "$jar" -o "$page" \
  "$KEYCLOAK_URL/realms/kong/protocol/openid-connect/auth?client_id=claude-code&response_type=code&scope=openid&state=$state&code_challenge=$challenge&code_challenge_method=S256&redirect_uri=$(jq -rn --arg u "$REDIRECT" '$u|@uri')"
action=$(sed -n 's/.*id="kc-form-login"[^>]*action="\([^"]*\)".*/\1/p' "$page" | head -1 | sed 's/&amp;/\&/g')
[ -n "$action" ] || action=$(grep -o 'action="[^"]*login-actions/authenticate[^"]*"' "$page" | head -1 | sed 's/^action="//; s/"$//; s/&amp;/\&/g')
[ -n "$action" ] && pass "login page served" || { bad "no login form found"; exit 1; }

hdrs=$(curl -s -c "$jar" -b "$jar" -o /dev/null -D - -X POST "$action" \
  --data-urlencode "username=$USER_NAME" --data-urlencode "password=$DEMO_USER_PASSWORD" -d credentialId=)
loc=$(grep -i '^location:' <<<"$hdrs" | head -1 | cut -d' ' -f2- | tr -d '\r')
echo "  next: ${loc%%\?*}?..."

case "$loc" in
  "$REDIRECT"*"code="*) bad "password alone returned an authorization code: NO DUO STEP" ;;
  https://"$DUO_HOST"/*) pass "sent to Duo ($DUO_HOST), no code issued" ;;
  "") bad "no redirect (HTTP: $(head -1 <<<"$hdrs" | tr -d '\r')) - wrong password or Keycloak error?" ;;
  *) bad "unexpected redirect: $loc" ;;
esac

echo "== The Duo request is signed, bound to the user, and ACCEPTED by Duo"
if [[ "$loc" == https://"$DUO_HOST"/* ]]; then
  req=$(sed -n 's/.*[?&]request=\([^&]*\).*/\1/p' <<<"$loc" | cut -d. -f2 | tr '_-' '/+')
  while [ $(( ${#req} % 4 )) -ne 0 ]; do req="$req="; done
  claims=$(base64 -d <<<"$req" 2>/dev/null)
  if [ -n "$claims" ]; then
    [ "$(jq -r .duo_uname <<<"$claims")" = "$USER_NAME" ] && pass "duo_uname = $USER_NAME" || bad "duo_uname is $(jq -r .duo_uname <<<"$claims")"
    ru=$(jq -r '.redirect_uri' <<<"$claims")
    [ "$ru" = "$KEYCLOAK_URL/realms/kong/duo-callback" ] && pass "redirect_uri has no query string ($ru)" || bad "redirect_uri is $ru (must be the query-free duo-callback URL)"
    [ -n "$(jq -r '.state // empty' <<<"$claims")" ] && pass "state present" || bad "no state"
  fi
  n=$(grep -o '[?&]client_id=' <<<"$loc" | wc -l | tr -d ' ')
  [ "$n" = 1 ] && pass "one client_id in Duo's URL" || bad "$n client_id parameters in Duo's URL (Duo rejects that)"
  # Ask Duo itself. An accepted request answers with a redirect or the prompt
  # page; a rejected one with JSON {"error": ...}. (This only loads the page:
  # no device is chosen, so no push is sent.)
  # Opt-in: an automated request for a real user's prompt (curl, no browser, no
  # cookies) is the kind of thing Duo's risk detection can "step up" the user for.
  if [ "${ASK_DUO:-false}" = true ]; then
    duo_resp=$(curl -s -m 20 -o "$page" -w '%{http_code}' "$loc")
    if grep -q '"error"' "$page" 2>/dev/null && jq -e .error "$page" >/dev/null 2>&1; then
      bad "Duo rejected the request (HTTP $duo_resp): $(jq -c . "$page")"
    else
      pass "Duo accepted the request (HTTP $duo_resp)"
    fi
  else
    echo "  SKIP  asking Duo to validate the request (set ASK_DUO=true; use a throwaway Duo user)"
  fi

  echo "== A bogus Duo answer is refused (the callback leg, no phone needed)"
  state=$(jq -r .state <<<"$claims")
  hdrs=$(curl -s -c "$jar" -b "$jar" -o /dev/null -D - "$KEYCLOAK_URL/realms/kong/duo-callback?state=$state&duo_code=not-a-real-code")
  back=$(grep -i '^location:' <<<"$hdrs" | head -1 | cut -d' ' -f2- | tr -d '\r')
  [[ "$back" == "$KEYCLOAK_URL/realms/kong/login-actions/authenticate"* ]] && pass "callback forwards to Keycloak's login step" || bad "callback did not forward (got: ${back:-nothing})"
  final=$(curl -s -c "$jar" -b "$jar" -o "$page" -D - -w '\n%{http_code}' "$back")
  code=${final##*$'\n'}; floc=$(grep -i '^location:' <<<"$final" | head -1 | tr -d '\r')
  if [[ "$floc" == *"$REDIRECT"* && "$floc" == *"code="* ]]; then bad "a bogus Duo answer produced an authorization code"
  elif [ "$code" = 403 ]; then pass "login refused (HTTP 403): Duo did not confirm"
  else bad "unexpected result: HTTP $code ${floc}"; fi
  # Single use: replaying the same callback finds nothing.
  code=$(curl -s -o /dev/null -w '%{http_code}' "$KEYCLOAK_URL/realms/kong/duo-callback?state=$state&duo_code=x")
  [ "$code" = 400 ] && pass "replaying the callback is refused (HTTP 400)" || bad "replayed callback answered HTTP $code"
fi

echo
[ "$fail" = 0 ] && echo "Passed: a correct password does not get a token without Duo." || echo "FAILED."
exit "$fail"
