#!/usr/bin/env bash
# Tests secret redaction in tool results, without a device or any account: the guard
# runs in front of a stand-in MCP server whose "show running-config" carries secrets.
# Usage: ./guard/tests/test-redaction.sh   (after: docker compose build cisco-guard)
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
IMAGE=kong-workshop-cisco-guard:latest; NET=kong-workshop; fail=0
pass() { printf '  PASS  %s\n' "$1"; }
bad()  { printf '  FAIL  %s\n' "$1"; fail=1; }
docker image inspect "$IMAGE" >/dev/null 2>&1 || { echo "Build the image first: docker compose build cisco-guard" >&2; exit 2; }
docker network inspect "$NET" >/dev/null 2>&1 || docker network create "$NET" >/dev/null
started=(); cleanup() { for c in "${started[@]:-}"; do [ -n "$c" ] && docker rm -f "$c" >/dev/null 2>&1; done; }; trap cleanup EXIT
docker rm -f red-test-upstream >/dev/null 2>&1
docker run -d --rm --name red-test-upstream --network "$NET" -v "$ROOT/guard/tests/fake_pyats.py":/f.py:ro mirror.gcr.io/python:3.12-slim python -u /f.py >/dev/null; started+=(red-test-upstream)
sleep 3
start_guard() { # <name> [env...]
  local name=guard-red-$1; shift; docker rm -f "$name" >/dev/null 2>&1
  docker run -d --rm --name "$name" --network "$NET" -e UPSTREAM_URL=http://red-test-upstream:8080/mcp -e PYATS_MCP_HTTP_TOKEN=t \
    -e DUO_MODE=mock -e AI_DEFENSE_MOCK=true -e AI_DEFENSE_MODE=monitor "$@" -v "$ROOT/guard/policy.yaml":/srv/policy.yaml:ro "$IMAGE" >/dev/null || return 1
  started+=("$name")
  for _ in $(seq 1 30); do docker run --rm --network "$NET" curlimages/curl -sf -m 2 "http://$name:8080/healthz" >/dev/null 2>&1 && return 0; sleep 1; done; return 1
}
call() { docker run --rm --network "$NET" curlimages/curl -s -m 20 -X POST "http://guard-red-$1:8080/mcp" -H 'Content-Type: application/json' -H 'Accept: application/json' -H 'X-Authenticated-User: red-test' -d "$2"; }
CFG='{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"pyats_show_running_config","arguments":{"device":"config"}}}'
VER='{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"pyats_run_show_command","arguments":{"device":"clean"}}}'
LEAKS='LEAKENABLE|LEAKUSER|LEAKCOMM|LEAKVTY'

echo "== on (default)"
start_guard on || bad "guard did not start"
b=$(call on "$CFG")
grep -qE "$LEAKS" <<<"$b" && bad "a secret reached the model: $(grep -oE "$LEAKS" <<<"$b" | head -1)" || pass "no secret in the reply"
jq -r '.result.content[0].text' <<<"$b" | grep -q 'username admin privilege 15 secret 9 <redacted>' && pass "line kept, value replaced" || bad "line shape lost: $(cut -c1-200 <<<"$b")"
jq -r '.result.content[0].text' <<<"$b" | grep -q 'ip address 10.0.0.1 255.255.255.0' && pass "non-secret lines untouched" || bad "non-secret line changed"
jq -e '.id==3 and .result.isError==false' >/dev/null 2>&1 <<<"$b" && pass "still a valid reply for the same id" || bad "reply shape broken"
ev=$(docker logs guard-red-on 2>&1 | grep '"event": "redaction"')
jq -e '.total==4 and .tool=="pyats_show_running_config" and .user=="red-test"' >/dev/null 2>&1 <<<"$ev" && pass "log: redaction event with counts" || bad "redaction event: $ev"
grep -qE "$LEAKS" <<<"$(docker logs guard-red-on 2>&1)" && bad "a secret reached the guard log" || pass "no secret in the guard log"
b=$(call on "$VER"); grep -q 'Version 17.9.4' <<<"$b" && pass "clean output unchanged" || bad "clean output altered"
[ "$(docker logs guard-red-on 2>&1 | grep -c '"event": "redaction"')" = 1 ] && pass "no event for clean output" || bad "event for clean output"
b=$(call on "[$CFG,$VER]"); grep -qE "$LEAKS" <<<"$b" && bad "batch leaked a secret" || pass "a batch is redacted too"

echo "== a result delivered by polling (tasks/get)"
POLL='{"jsonrpc":"2.0","id":9,"method":"tasks/get","params":{"taskId":"abc"}}'
b=$(call on "$POLL"); grep -qE "$LEAKS" <<<"$b" && bad "tasks/get leaked a secret" || pass "completed task result is redacted"
grep -q '<redacted>' <<<"$b" && pass "and still carries the config" || bad "result lost: $(cut -c1-160 <<<"$b")"
b=$(call on '{"jsonrpc":"2.0","id":10,"method":"tasks/get","params":{"taskId":"pending"}}'); jq -e '.result.status=="working"' >/dev/null 2>&1 <<<"$b" && pass "status-only poll untouched" || bad "status poll altered: $b"
docker logs guard-red-on 2>&1 | grep -q '"event": "mcp_result_shape"' && pass "log: result shape recorded (keys only)" || bad "no result shape event"

echo "== AI Defense never sees the secrets"
start_guard order -e AI_DEFENSE_MODE=block || bad "guard did not start"
# The mock matches the phrase; put it NEXT TO a secret and check what the inspector would receive is the redacted text.
docker exec guard-red-order python -B -c "
import redactor, inspector as i, json
req={'method':'tools/call','params':{'name':'x'}}
t=redactor.redact_text('enable secret 9 LEAKENABLE')
m=json.dumps(i.response_message(req,{'content':[{'type':'text','text':t}]}))
assert 'LEAKENABLE' not in m, m
print('ok')" 2>&1 | grep -q '^ok' && pass "redaction runs before the inspection message is built" || bad "inspection message would carry a secret"
b=$(call order "$CFG"); grep -qE "$LEAKS" <<<"$b" && bad "secret with AI Defense in block mode" || pass "no secret with AI Defense on"

echo "== off (GUARD_REDACT=false)"
start_guard off -e GUARD_REDACT=false || bad "guard did not start"
grep -q LEAKENABLE <<<"$(call off "$CFG")" && pass "secrets pass through when switched off" || bad "redacted although disabled"

echo; [ "$fail" = 0 ] && echo "All checks passed." || echo "Some checks FAILED."; exit "$fail"
