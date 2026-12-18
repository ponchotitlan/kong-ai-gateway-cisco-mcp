#!/usr/bin/env bash
# Tests the Duo approval gate WITHOUT Duo or a phone. For each scenario it starts a
# throwaway cisco-guard on the compose network with a mock approver, then calls a
# gated tool (and an ungated one) through it and checks the answer AND the log.
#
#   allow         -> forwarded to pyATS
#   deny          -> refused, pyATS never called, the model is told nothing ran
#   timeout       -> refused
#   down          -> refused (Duo unavailable: fail closed)
#   unconfigured  -> refused (real mode with no Duo keys: fail closed)
#   ungated tools -> always pass, even when Duo is down
#   batch         -> a gated call inside a batch is refused
#   push text     -> shows tool/device/first lines; secret lines redacted
#
# Needs: pyats-mcp running and the image built (docker compose build cisco-guard).
# Usage: ./guard/tests/test-approval.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
IMAGE=kong-workshop-cisco-guard:latest
NET=kong-workshop
fail=0
pass() { printf '  PASS  %s\n' "$1"; }
bad()  { printf '  FAIL  %s\n' "$1"; fail=1; }

docker image inspect "$IMAGE" >/dev/null 2>&1 || { echo "Build the image first: docker compose build cisco-guard" >&2; exit 2; }
docker inspect pyats-mcp >/dev/null 2>&1 || { echo "pyats-mcp is not running" >&2; exit 2; }
TOKEN=$(docker exec cisco-guard printenv PYATS_MCP_HTTP_TOKEN 2>/dev/null)
[ -n "$TOKEN" ] || { echo "cisco-guard must be running to read the pyATS token" >&2; exit 2; }
started=()
cleanup() { for c in "${started[@]:-}"; do [ -n "$c" ] && docker rm -f "$c" >/dev/null 2>&1; done; }
trap cleanup EXIT

start_guard() { # <name> <mode: mock|real> <mock result>
  local name=guard-test-$1
  docker rm -f "$name" >/dev/null 2>&1
  docker run -d --rm --name "$name" --network "$NET" \
    -e UPSTREAM_URL=http://pyats-mcp:8080/mcp -e PYATS_MCP_HTTP_TOKEN="$TOKEN" \
    -e DUO_MODE="$2" -e DUO_MOCK_RESULT="${3:-allow}" -e DUO_MOCK_DELAY=0.1 \
    -v "$ROOT/guard/policy.yaml":/srv/policy.yaml:ro "$IMAGE" >/dev/null || return 1
  started+=("$name")
  for _ in $(seq 1 30); do
    docker run --rm --network "$NET" curlimages/curl -sf -m 2 "http://$name:8080/healthz" >/dev/null 2>&1 && return 0
    sleep 1
  done
  echo "guard $name did not start:" >&2; docker logs "$name" >&2; return 1
}

H=(-H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -H 'X-Authenticated-User: approval-test')
rpc() { docker run --rm --network "$NET" curlimages/curl -s -m 30 -X POST "http://guard-test-$1:8080/mcp" "${H[@]}" ${SID:+-H "Mcp-Session-Id: $SID"} -d "$2"; }
open_session() {
  SID=$(docker run --rm --network "$NET" curlimages/curl -s -m 15 -D - -o /dev/null -X POST "http://guard-test-$1:8080/mcp" "${H[@]}" \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"approval-test","version":"0"}}}' \
    | awk 'tolower($1)=="mcp-session-id:"{print $2}' | tr -d '\r')
  rpc "$1" '{"jsonrpc":"2.0","method":"notifications/initialized"}' >/dev/null
}
CFG='{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"pyats_configure_device","arguments":{"device_name":"mock-no-such-device","config_commands":"interface Gi1/0/1\nshutdown\nusername bob secret hunter2\nlogging host 10.0.0.1"}}}'
LIST='{"jsonrpc":"2.0","id":8,"method":"tools/list"}'
events() { docker logs "guard-test-$1" 2>&1 | grep '^{' ; }

scenario() { # <name> <mode> <mock result> <expect: forwarded|refused> <text the refusal must contain>
  local name=$1 expect=$4 must=$5
  echo "== $name"
  start_guard "$name" "$2" "$3" || { bad "guard did not start"; return; }
  open_session "$name"
  local body; body=$(rpc "$name" "$CFG")
  if [ "$expect" = forwarded ]; then
    # Positive proof it reached pyATS: a JSON-RPC answer for our id that the guard did not write.
    if grep -q 'Not run:' <<<"$body"; then bad "refused, expected forwarded: $(cut -c1-160 <<<"$body")"
    elif jq -e '.id == 7 and (.result != null or .error != null)' >/dev/null 2>&1 <<<"$body"; then pass "forwarded to pyATS (it answered: $(jq -c 'if .error then {error: .error.message} else {isError: .result.isError} end' <<<"$body" | cut -c1-90))"
    else bad "not a JSON-RPC answer from pyATS: $(cut -c1-160 <<<"$body")"; fi
    [ "$(events "$name" | jq -s '[.[] | select(.event=="mcp_request" and .messages[0].tool=="pyats_configure_device" and .upstream_status!=null)] | length')" = 1 ] \
      && pass "log: forwarded with an upstream status" || bad "log has no forwarded gated request"
  else
    jq -e '.result.isError == true' >/dev/null 2>&1 <<<"$body" && pass "refused as a tool error the model can read" || bad "not a tool error: $(cut -c1-160 <<<"$body")"
    grep -qi "$must" <<<"$body" && pass "message says: $must" || bad "message lacks '$must': $(cut -c1-200 <<<"$body")"
    grep -q 'Nothing was changed' <<<"$body" && pass "tells the model nothing ran" || bad "does not say nothing ran"
    [ "$(events "$name" | jq -s '[.[] | select(.event=="mcp_request" and .messages[0].tool=="pyats_configure_device" and .upstream_status!=null)] | length')" = 0 ] \
      && pass "log: never sent to pyATS" || bad "a refused call reached pyATS"
    [ "$(events "$name" | jq -s '[.[] | select(.event=="mcp_request" and .blocked==true)] | length')" = 1 ] && pass "log: blocked=true" || bad "log has no blocked request"
  fi
}

scenario allow        mock allow   forwarded ""
echo "== push text (from the allow run)"
push=$(events allow | jq -c 'select(.event=="duo_decision") | .push')
echo "  push shown: $push"
[ "$(jq -r .Tool <<<"$push")" = pyats_configure_device ] && pass "shows the tool" || bad "tool missing"
[ "$(jq -r .Target <<<"$push")" = mock-no-such-device ] && pass "shows the device" || bad "device missing"
jq -r .Details <<<"$push" | grep -q '^interface Gi1/0/1; shutdown (+2 more lines)$' && pass "shows the first two lines and the count" || bad "details wrong: $(jq -r .Details <<<"$push")"
docker logs guard-test-allow 2>&1 | grep -q hunter2 && bad "a secret reached the log" || pass "the secret line never reaches the log or the push"
events allow | jq -c 'select(.event=="mcp_request")' | grep -q 'interface Gi1' && bad "command text in the request log" || pass "request log has no arguments"
[ "$(events allow | jq -r 'select(.event=="duo_decision") | .user')" = approval-test ] && pass "approval is for the logged-in user" || bad "wrong user in the decision"

scenario deny         mock deny    refused "denied"
scenario timeout      mock timeout refused "within 45 seconds"
scenario down         mock down    refused "unavailable"
scenario unconfigured real ""      refused "not configured"

echo "== Ungated tools pass even when Duo is down"
open_session down
body=$(rpc down "$LIST"); jq -e '.result.tools | length > 30' >/dev/null 2>&1 <<<"$body" && pass "tools/list works ($(jq '.result.tools|length' <<<"$body") tools)" || bad "tools/list failed: $(cut -c1-120 <<<"$body")"
[ "$(events down | jq -s '[.[] | select(.event=="duo_decision")] | length')" = 1 ] && pass "no approval asked for tools/list" || bad "tools/list triggered an approval"

echo "== A gated call inside a batch is refused"
body=$(rpc allow "[$CFG,$LIST]")
grep -q 'cannot be called inside a batch' <<<"$body" && pass "refused" || bad "batch not refused: $(cut -c1-160 <<<"$body")"
[ "$(events allow | jq -s '[.[] | select(.reason=="gated_tool_in_batch")] | length')" = 1 ] && pass "log: gated_tool_in_batch" || bad "no batch log line"

echo
[ "$fail" = 0 ] && echo "All checks passed." || echo "Some checks FAILED."
exit "$fail"
