#!/usr/bin/env bash
# The real thing, with a phone: sends ONE Duo push to <user> for a harmless
# gated call (pyats_configure_device on a device that doesn't exist, so nothing
# on any device can change), waits for your answer, and shows what the guard did.
#
#   ./guard/tests/real-push.sh netops-admin-user
#
# The push shows: Tool, Target (a made-up device name) and Details (two lines).
# Approve it -> the guard forwards the call to pyATS (which reports no such device).
# Deny it, or ignore it for 45 seconds -> the guard refuses and says nothing ran.
#
# This goes straight to the guard (no Kong, no Keycloak login): it tests the
# approval, not the sign-in. It does send a real push, and Duo logs it as an
# attempt for that user, so use it deliberately and not in a loop.
set -uo pipefail
USER_NAME="${1:-}"
[ -n "$USER_NAME" ] || { echo "Usage: $0 <duo-username>   (e.g. netops-admin-user)" >&2; exit 2; }
docker inspect cisco-guard >/dev/null 2>&1 || { echo "cisco-guard is not running" >&2; exit 2; }
mode=$(docker logs cisco-guard 2>&1 | grep '"event": "start"' | tail -1 | jq -r .duo_mode)
[ "$mode" = duo ] || { echo "The guard is in '$mode' mode, not real Duo. Check DUO_AUTH_* in .env and GUARD_DUO_MODE." >&2; exit 2; }

echo "This will send a Duo push to '$USER_NAME' within a few seconds."
read -r -p "Continue? [y/N] " yn; [ "$yn" = y ] || [ "$yn" = Y ] || { echo "Cancelled."; exit 0; }

net=$(docker inspect cisco-guard --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}')
c() { docker run --rm --network "$net" curlimages/curl -s -m 70 "$@"; }
H=(-H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -H "X-Authenticated-User: $USER_NAME")
sid=$(c -D - -o /dev/null -X POST http://cisco-guard:8080/mcp "${H[@]}" \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"real-push","version":"0"}}}' \
  | awk 'tolower($1)=="mcp-session-id:"{print $2}' | tr -d '\r')
c -o /dev/null -X POST http://cisco-guard:8080/mcp "${H[@]}" -H "Mcp-Session-Id: $sid" -d '{"jsonrpc":"2.0","method":"notifications/initialized"}'

echo "Push sent. Answer it on your phone (45 s)..."
start=$(date +%s)
body=$(c -X POST http://cisco-guard:8080/mcp "${H[@]}" -H "Mcp-Session-Id: $sid" \
  -d '{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"pyats_configure_device","arguments":{"device_name":"duo-push-test-device","config_commands":"! approval test, changes nothing\nno such command"}}}')
echo "Answered after $(( $(date +%s) - start )) s."
echo
echo "== What the guard returned"
echo "$body" | jq -r '.result.content[0].text // .error.message // .' 2>/dev/null | cut -c1-300
echo
echo "== Guard decision"
docker logs cisco-guard 2>&1 | grep '"event": "duo_decision"' | tail -1 | jq '{user, tool, result, reason, txid, latency_ms, push}'
