#!/usr/bin/env bash
# Renovate config validation (official renovate-config-validator: schema,
# option names, and config migrations). Shared by CI (ci.yaml validate job)
# and local `just validate-renovate`.
# Passing the filename makes the validator treat it as global self-hosted
# config; --no-global restores repo-level semantics for renovate.json.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "==> Renovate config validation (renovate-config-validator)"
if ! npx --yes --package renovate -- renovate-config-validator renovate.json --no-global; then
  if [ -n "${GITHUB_ACTIONS:-}" ]; then
    echo "::error file=renovate.json::Renovate config validation failed"
  else
    echo "❌ Renovate config validation failed" >&2
  fi
  exit 1
fi
echo "✅ validate-renovate: OK"