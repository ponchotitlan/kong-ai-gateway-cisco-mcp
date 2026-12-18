#!/usr/bin/env bash
# Runs the guard's unit tests in a throwaway container (no Duo, no network).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
docker run --rm -v "$ROOT/guard":/srv:ro -w /srv kong-workshop-cisco-guard:latest python -B -m unittest discover -s tests -v
