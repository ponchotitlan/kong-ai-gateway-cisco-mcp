#!/usr/bin/env bash
# Prepares a Splunk Cloud stack for the MCP events that Vector sends:
#   1. the "kong_mcp" event index                  (Admin Config Service, ACS)
#   2. the "kong-mcp" HEC token, limited to it      (ACS) -> SPLUNK_HEC_TOKEN in .env
#   3. the "MCP tool usage" Dashboard Studio dashboard, splunk/mcp-tools.json,
#      in the Search app, shared with the app       (REST API on port 8089)
#   4. a check that SPLUNK_HEC_ENDPOINT answers and SPLUNK_HEC_TOKEN works
# Safe to re-run: existing objects are reused, the dashboard is overwritten.
#
# Free trial stacks (prd-p-xxxxx) have no ACS - it accepts the connection but
# never answers - and port 8089 is closed until your IP is on the stack's
# "search-api" allow list. Steps 1-2 are skipped on trials, every call has a
# time limit, and when a step can't run the script says what to do in Splunk
# Web instead (docs/observability.md#option-b-click-it-together-in-splunk-web).
#
# Usage: ./splunk/setup.sh   (reads SPLUNK_* from .env)
#        FORCE_ACS=1 ./splunk/setup.sh   (try ACS even on a prd-p-* stack)
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="$ROOT_DIR/.env"
set -a; . "$ENV_FILE"; set +a

: "${SPLUNK_STACK:?Set SPLUNK_STACK in .env (the <stack> in https://<stack>.splunkcloud.com)}"
: "${SPLUNK_INDEX:=kong_mcp}"
: "${SPLUNK_HEC_VERIFY_TLS:=true}"
HEC_NAME=kong-mcp
DASHBOARD=kong_mcp_tools
MANUAL="docs/observability.md, 'Option B: click it together in Splunk Web'"

ACS="https://admin.splunk.com/$SPLUNK_STACK/adminconfig/v2"
REST="https://$SPLUNK_STACK.splunkcloud.com:8089/servicesNS/nobody/search"

TRIAL=false
case "$SPLUNK_STACK" in prd-p-*) TRIAL=true ;; esac
USE_ACS=true
if [ "$TRIAL" = true ] && [ -z "${FORCE_ACS:-}" ]; then USE_ACS=false; fi

# curl wrapper with time limits: body in $body, HTTP status in $code
# (000 = no answer: unreachable or timed out).
call() {
  local out
  out=$(curl -s --connect-timeout 10 --max-time 30 -w '\n%{http_code}' "$@") || { code=000; body=""; return 0; }
  code=${out##*$'\n'}
  body=${out%$'\n'*}
}
auth=(-H "Authorization: Bearer ${SPLUNK_TOKEN:-}")

need_token() {
  if [ -z "${SPLUNK_TOKEN:-}" ] || [[ $SPLUNK_TOKEN == \<* ]]; then
    echo "   SPLUNK_TOKEN isn't set in .env (Splunk Web: Settings > Tokens); skipping" >&2
    return 1
  fi
}

# ---------------------------------------------------------------------------
echo "1. Index '$SPLUNK_INDEX'"
if [ "$USE_ACS" = false ]; then
  echo "   skipped: '$SPLUNK_STACK' is a trial stack, which has no ACS" >&2
  echo "   -> Splunk Web: Settings > Indexes > New Index, name '$SPLUNK_INDEX' ($MANUAL, B1)" >&2
elif need_token; then
  call "$ACS/indexes/$SPLUNK_INDEX" "${auth[@]}"
  if [ "$code" = 404 ] && [[ $body == *stack-not-found* ]]; then
    echo "   ACS doesn't know a stack called '$SPLUNK_STACK'; check SPLUNK_STACK in .env" >&2
    exit 1
  elif [ "$code" = 200 ]; then
    echo "   exists"
  elif [ "$code" = 404 ]; then
    call -X POST "$ACS/indexes" "${auth[@]}" -H "Content-Type: application/json" \
      -d "$(jq -n --arg n "$SPLUNK_INDEX" '{name: $n, datatype: "event", searchableDays: 90}')"
    echo "   created (HTTP $code); it takes a minute or two to become usable"
  else
    [ "$code" = 000 ] && USE_ACS=false   # ACS didn't answer; don't wait for it again in step 2
    echo "   ACS answered HTTP $code ${body:-(no answer within 30 s)}" >&2
    echo "   -> Splunk Web: Settings > Indexes > New Index, name '$SPLUNK_INDEX' ($MANUAL, B1)" >&2
  fi
fi

# ---------------------------------------------------------------------------
echo "2. HEC token '$HEC_NAME'"
HEC_TOKEN=""
if [ "$USE_ACS" = true ] && need_token; then
  call "$ACS/inputs/http-event-collectors/$HEC_NAME" "${auth[@]}"
  if [ "$code" = 404 ]; then
    call -X POST "$ACS/inputs/http-event-collectors" "${auth[@]}" -H "Content-Type: application/json" \
      -d "$(jq -n --arg n "$HEC_NAME" --arg i "$SPLUNK_INDEX" '{
            name: $n, defaultIndex: $i, allowedIndexes: [$i],
            defaultSourcetype: "kong:mcp", disabled: false, useACK: false}')"
  fi
  if [ "$code" = 200 ] || [ "$code" = 202 ]; then
    HEC_TOKEN=$(jq -r '."http-event-collector".token // empty' <<<"$body")
  else
    echo "   ACS answered HTTP $code ${body:-(no answer within 30 s)}" >&2
  fi
else
  echo "   skipped: needs ACS" >&2
fi
if [ -n "$HEC_TOKEN" ]; then
  if grep -q '^SPLUNK_HEC_TOKEN=' "$ENV_FILE"; then
    tmp=$(mktemp)
    sed "s|^SPLUNK_HEC_TOKEN=.*|SPLUNK_HEC_TOKEN=$HEC_TOKEN|" "$ENV_FILE" >"$tmp" && cat "$tmp" >"$ENV_FILE"
    rm -f "$tmp"
  else
    echo "SPLUNK_HEC_TOKEN=$HEC_TOKEN" >>"$ENV_FILE"
  fi
  SPLUNK_HEC_TOKEN=$HEC_TOKEN
  echo "   ready; SPLUNK_HEC_TOKEN written to .env"
else
  echo "   -> Splunk Web: Settings > Data inputs > HTTP Event Collector > New Token, name '$HEC_NAME'," >&2
  echo "      source type 'kong:mcp', allowed index '$SPLUNK_INDEX'; put it in .env as SPLUNK_HEC_TOKEN ($MANUAL, B2)" >&2
fi

# ---------------------------------------------------------------------------
echo "3. Dashboards"
deploy_dashboard() { # <view name> <label> <definition file>
  local view=$1 label=$2 file=$3 json xml
  echo "   '$label'"
  # A Dashboard Studio dashboard is stored as <dashboard version="2"> with the
  # JSON definition inside.
  json=$(jq -c . "$ROOT_DIR/$file" | sed "s|index=kong_mcp |index=$SPLUNK_INDEX |g")
  xml="<dashboard version=\"2\" theme=\"dark\">
  <label>$label</label>
  <definition><![CDATA[$json]]></definition>
</dashboard>"
  call "$REST/data/ui/views/$view" "${auth[@]}"
  if [ "$code" = 200 ]; then
    call -X POST "$REST/data/ui/views/$view" "${auth[@]}" --data-urlencode "eai:data=$xml"
  elif [ "$code" = 404 ]; then
    call -X POST "$REST/data/ui/views" "${auth[@]}" \
      --data-urlencode "name=$view" --data-urlencode "eai:data=$xml"
  fi
  if [ "$code" = 200 ] || [ "$code" = 201 ]; then
    call -X POST "$REST/data/ui/views/$view/acl" "${auth[@]}" \
      -d sharing=app -d owner=nobody -d perms.read='*'
    echo "   https://$SPLUNK_STACK.splunkcloud.com/en-US/app/search/$view"
  else
    echo "   REST API on port 8089 answered HTTP $code (000: closed; your IP isn't on the search-api allow list)" >&2
    echo "   -> Splunk Web: Search & Reporting > Dashboards > Create New Dashboard > Dashboard Studio, Absolute," >&2
    echo "      then Source (</>) and paste $file ($MANUAL, B3)" >&2
  fi
}
if need_token; then
  deploy_dashboard "$DASHBOARD" "MCP tool usage (Kong AI Gateway)" splunk/mcp-tools.json
  deploy_dashboard "${DASHBOARD}_guard" "Cisco guard: Duo approvals and AI Defense" splunk/cisco-guard.json
fi

# ---------------------------------------------------------------------------
echo "4. HEC endpoint ${SPLUNK_HEC_ENDPOINT:-(not set)}"
if [ "$TRIAL" = true ]; then
  want="https://$SPLUNK_STACK.splunkcloud.com:8088"
  if [ "${SPLUNK_HEC_ENDPOINT:-}" != "$want" ] || [ "$SPLUNK_HEC_VERIFY_TLS" != false ]; then
    echo "   trial stacks need SPLUNK_HEC_ENDPOINT=$want and SPLUNK_HEC_VERIFY_TLS=false in .env" >&2
  fi
fi
tls=(); [ "$SPLUNK_HEC_VERIFY_TLS" = false ] && tls=(-k)
if [ -z "${SPLUNK_HEC_ENDPOINT:-}" ]; then
  echo "   SPLUNK_HEC_ENDPOINT isn't set in .env" >&2
else
  call ${tls[@]+"${tls[@]}"} "$SPLUNK_HEC_ENDPOINT/services/collector/health"
  if [ "$code" != 200 ]; then
    echo "   not reachable (HTTP $code); check SPLUNK_HEC_ENDPOINT and SPLUNK_HEC_VERIFY_TLS" >&2
  elif [ -z "${SPLUNK_HEC_TOKEN:-}" ] || [[ $SPLUNK_HEC_TOKEN == \<* ]]; then
    echo "   reachable; SPLUNK_HEC_TOKEN isn't set yet" >&2
  else
    # An empty POST checks the token without storing anything:
    # "No data" (code 5) = token OK, "Invalid token" (4), "Token disabled" (1).
    call ${tls[@]+"${tls[@]}"} -X POST "$SPLUNK_HEC_ENDPOINT/services/collector/event" \
      -H "Authorization: Splunk $SPLUNK_HEC_TOKEN"
    case "$(jq -r '.code // empty' <<<"$body" 2>/dev/null)" in
      5) echo "   reachable, SPLUNK_HEC_TOKEN accepted" ;;
      *) echo "   reachable, but the token check answered HTTP $code: $body" >&2 ;;
    esac
  fi
fi

echo
echo "Next: docker compose --profile observability up -d --force-recreate vector"
