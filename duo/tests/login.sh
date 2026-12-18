#!/usr/bin/env bash
# The real thing, with a human: browser login as one of the demo users, Duo
# push on your phone, then shows what the resulting token contains and whether
# Kong accepts it. Same Authorization Code + PKCE login Claude Code does, with
# the claude-code client, so this proves what Claude Code will get.
#
# It listens on localhost:33418 for the callback, the port claude-code allows,
# so stop Claude Code's own login first (or run this before it).
#
# Usage: ./duo/tests/login.sh        (opens your browser)
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
KEYCLOAK_URL="${KEYCLOAK_URL:-http://localhost:8080}"
MCP_URL="${MCP_URL:-http://localhost:8010/pyats-tools}"
PORT=33418
REDIRECT="http://localhost:$PORT/callback"
out=$(mktemp -d); trap 'rm -rf "$out"; [ -z "${LISTENER:-}" ] || kill "$LISTENER" 2>/dev/null || true' EXIT

verifier=$(openssl rand -base64 48 | tr '+/' '-_' | tr -d '=\n')
challenge=$(printf '%s' "$verifier" | openssl dgst -sha256 -binary | base64 | tr '+/' '-_' | tr -d '=\n')
state=$(openssl rand -hex 12)
url="$KEYCLOAK_URL/realms/kong/protocol/openid-connect/auth?client_id=claude-code&response_type=code&scope=openid&state=$state&code_challenge=$challenge&code_challenge_method=S256&redirect_uri=$(jq -rn --arg u "$REDIRECT" '$u|@uri')"

# One-shot callback listener.
python3 -I - "$PORT" "$out/query" <<'PY' &
import sys, http.server, urllib.parse
port, path = int(sys.argv[1]), sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        q = urllib.parse.urlparse(self.path)
        if q.path != "/callback":
            self.send_response(404); self.end_headers(); return
        open(path, "w").write(q.query)
        self.send_response(200); self.send_header("Content-Type", "text/html"); self.end_headers()
        self.wfile.write(b"<h3>Login finished - you can close this tab and go back to the terminal.</h3>")
        self.server.done = True
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", port), H); s.done = False
s.timeout = 1
import time; end = time.time() + 300
while not s.done and time.time() < end: s.handle_request()
PY
LISTENER=$!
sleep 1
echo "Opening the browser. Log in (netops-admin-user or netops-viewer-user), then approve the Duo push."
echo "$url"
(open "$url" 2>/dev/null || xdg-open "$url" 2>/dev/null || echo "Open the URL above in your browser.") >/dev/null 2>&1

for _ in $(seq 1 300); do [ -s "$out/query" ] && break; sleep 1; done
[ -s "$out/query" ] || { echo "Timed out waiting for the login." >&2; exit 1; }
q=$(cat "$out/query")
get() { sed -n "s/.*\(^\|&\)$1=\([^&]*\).*/\2/p" <<<"$q" | head -1; }
[ "$(get state)" = "$state" ] || { echo "State mismatch." >&2; exit 1; }
[ -z "$(get error)" ] || { echo "Login failed: $(get error): $(get error_description | sed 's/+/ /g')" >&2; exit 1; }

resp=$(curl -s "$KEYCLOAK_URL/realms/kong/protocol/openid-connect/token" -d client_id=claude-code \
  -d grant_type=authorization_code -d "code=$(get code)" --data-urlencode "redirect_uri=$REDIRECT" -d "code_verifier=$verifier")
TOKEN=$(jq -r '.access_token // empty' <<<"$resp")
[ -n "$TOKEN" ] || { echo "No token: $(jq -c . <<<"$resp")" >&2; exit 1; }

claims=$(cut -d. -f2 <<<"$TOKEN" | tr '_-' '/+' | { p=$(cat); while [ $(( ${#p} % 4 )) -ne 0 ]; do p="$p="; done; base64 -d <<<"$p"; })
echo
echo "== Token claims"
jq '{preferred_username, groups, amr, duo_proof: (.amr // [] | index("duo") != null), expires_in_s: (.exp - .iat)}' <<<"$claims"

echo "== Kong"
code=$(curl -s -m 15 -o /dev/null -w '%{http_code}' -X POST "$MCP_URL" -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"duo-login","version":"0"}}}')
case "$code" in
  401|403) echo "Kong refused the token (HTTP $code)" ;;
  200) echo "Kong accepted the token (HTTP 200)" ;;
  *) echo "Kong accepted the token; the upstream MCP server answered HTTP $code" ;;
esac
