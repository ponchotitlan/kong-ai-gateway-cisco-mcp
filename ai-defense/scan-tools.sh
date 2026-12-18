#!/usr/bin/env bash
# Scans the pyATS MCP tool definitions with Cisco AI Defense and writes a report to
# ai-defense/reports/. Run it before publishing an MCP server and on a schedule
# (cron: 0 6 * * 1 cd <repo> && ./ai-defense/scan-tools.sh).
#
# Uses the cisco-guard image and the AI_DEFENSE_* values of .env. Reads tools/list
# straight from pyats-mcp (the unfiltered list, not what a given role sees).
#   AI_DEFENSE_MOCK=true ./ai-defense/scan-tools.sh   dry run, no tenant needed
# Exit: 0 clean, 1 something blocked/redacted, 2 scan failed.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
set -a; [ -f .env ] && . ./.env; set +a
docker image inspect kong-workshop-cisco-guard:latest >/dev/null 2>&1 || docker compose build cisco-guard
mkdir -p ai-defense/reports
docker run --rm --network kong-workshop \
  -e UPSTREAM_URL=http://pyats-mcp:8080/mcp \
  -e PYATS_MCP_HTTP_TOKEN="${PYATS_MCP_HTTP_TOKEN:-workshop-pyats-mcp-token}" \
  -e AI_DEFENSE_API_KEY="${AI_DEFENSE_API_KEY:-}" -e AI_DEFENSE_REGION="${AI_DEFENSE_REGION:-us}" \
  -e AI_DEFENSE_URL="${AI_DEFENSE_URL:-}" -e AI_DEFENSE_API="${AI_DEFENSE_API:-chat}" -e AI_DEFENSE_MOCK="${AI_DEFENSE_MOCK:-}" \
  -v "$ROOT/ai-defense/reports":/reports --user "$(id -u):$(id -g)" \
  kong-workshop-cisco-guard:latest python -B scan_tools.py /reports
