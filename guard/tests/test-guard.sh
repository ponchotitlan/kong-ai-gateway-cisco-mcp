#!/usr/bin/env bash
# Tests cisco-guard directly, from a container on the compose network (it has
# no published port). Needs: docker compose up -d cisco-guard pyats-mcp
#
#   1. not published on the host
#   2. no identity header                       -> 401 (never forwarded)
#   3. identity, caller's own Authorization     -> 200 (the guard swaps in the
#      pyATS token; the caller's credential never reaches pyATS)
#   4. other paths                              -> 404
#   5. control: pyATS directly, no token        -> 401 (the guard is what makes it work)
#   6. one JSON log line per request, with no secrets in it
#
# Usage: ./guard/tests/test-guard.sh
set -uo pipefail
fail=0
pass() { printf '  PASS  %s\n' "$1"; }
bad()  { printf '  FAIL  %s\n' "$1"; fail=1; }
net=$(docker inspect cisco-guard --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}' 2>/dev/null)
[ -n "$net" ] || { echo "cisco-guard is not running" >&2; exit 2; }
c() { docker run --rm --network "$net" curlimages/curl -s -m 15 "$@"; }
INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"guard-test","version":"0"}}}'
H=(-H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream')

echo "== Exposure"
[ -z "$(docker port cisco-guard 2>/dev/null)" ] && pass "no port published on the host" || bad "cisco-guard publishes: $(docker port cisco-guard)"

echo "== Requests"
code=$(c -o /dev/null -w '%{http_code}' -X POST http://cisco-guard:8080/mcp "${H[@]}" -d "$INIT")
[ "$code" = 401 ] && pass "no identity header -> 401" || bad "no identity header -> HTTP $code"
code=$(c -o /dev/null -w '%{http_code}' -X POST http://cisco-guard:8080/mcp "${H[@]}" -H 'X-Authenticated-User: guard-test' -H 'Authorization: Bearer the-callers-own-token' -d "$INIT")
[ "$code" = 200 ] && pass "identity + caller's own bearer -> 200 (guard supplied pyATS's token)" || bad "identity + caller's bearer -> HTTP $code"
code=$(c -o /dev/null -w '%{http_code}' http://cisco-guard:8080/other -H 'X-Authenticated-User: guard-test')
[ "$code" = 404 ] && pass "other path -> 404" || bad "other path -> HTTP $code"
code=$(c -o /dev/null -w '%{http_code}' -X POST http://pyats-mcp:8080/mcp "${H[@]}" -d "$INIT")
[ "$code" = 401 ] && pass "control: pyATS without its token -> 401" || bad "control: pyATS answered HTTP $code"

echo "== Log"
logs=$(docker logs cisco-guard 2>&1 | grep '"event": "mcp_request"' | tail -3)
[ -n "$logs" ] && pass "mcp_request events are logged: $(tail -1 <<<"$logs" | jq -c '{user, messages, upstream_status}')" || bad "no mcp_request log line"
tok=$(docker exec cisco-guard printenv PYATS_MCP_HTTP_TOKEN)
docker logs cisco-guard 2>&1 | grep -qF -- "$tok" && bad "the pyATS token appears in the guard's log" || pass "the pyATS token is not in the log"
docker logs cisco-guard 2>&1 | grep -q 'the-callers-own-token' && bad "a caller credential appears in the log" || pass "no caller credential in the log"

echo
[ "$fail" = 0 ] && echo "All checks passed." || echo "Some checks FAILED."
exit "$fail"
