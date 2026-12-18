#!/usr/bin/env bash
# Builds the pyATS MCP image: the upstream project first (tagged
# pyats-mcp-base), then pyats/Dockerfile on top of it (adds telnet), tagged
# pyats-mcp. Re-run to pick up a newer upstream.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
docker compose --profile build-only build pyats-mcp-base
docker compose build pyats-mcp
echo "Built pyats-mcp:latest. Apply it with: docker compose up -d --force-recreate pyats-mcp"
