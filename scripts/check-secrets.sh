#!/usr/bin/env bash
# Secret scan (detect-secrets, baseline-gated). Shared by CI (ci.yaml validate
# job) and local `just validate-secrets`.
# Installs into a throwaway venv: ubuntu-24.04 runners mark the system Python
# externally managed (PEP 668), so `pip install` into it fails outright.
set -euo pipefail
cd "$(dirname "$0")/.."

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT
venv="$tmpdir/secrets-venv"
python3 -m venv "$venv"
"$venv/bin/pip" install --quiet detect-secrets==1.5.0  # pragma: allowlist secret -- `detect-secrets==` pin trips KeywordDetector; not a secret

# Fails on NEW secrets vs .secrets.baseline; never auto-updates it.
# To accept a finding: `detect-secrets audit .secrets.baseline` locally.
# SOPS ciphertext (*.enc.yaml) and public age keys (.sops.yaml) are excluded:
# ciphertext is safe-by-design and churns on every re-encryption
# (hash-baselining it would break CI on each rotation); .sops.yaml holds
# only public recipient keys. Templated placeholder field names stay scanned
# via the baseline.
git ls-files -z | xargs -0 "$venv/bin/detect-secrets-hook" --baseline .secrets.baseline --exclude-files '\.enc\.yaml$|\.sops\.yaml$'
echo "✅ validate-secrets: OK"