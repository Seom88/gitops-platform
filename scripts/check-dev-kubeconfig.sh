#!/usr/bin/env bash
# Dev-kubeconfig early-guard contract: .devcontainer/scripts/
# dev-kubeconfig.sh runs on the HOST from initializeCommand and stages
# kubeconfigs under $HOME/.kube/devcontainer. Its two hard-exit security
# guards run before any cluster access and pin here with `env -i` +
# scratch HOME + a throwaway git repo — no kubeconfig, no cluster:
#   - invoked outside a git checkout → refuse (cannot resolve repo root)
#   - staging dir resolving INSIDE the repo tree → refuse (staged creds
#     would be bind-mounted into the container / committed by accident)
# Later stages (token minting, TLS handling) need real kubeconfigs and
# stay local-only, like the script itself.
# Shared by CI (ci.yaml validate job) and local `just validate-dev-kubeconfig`.
set -euo pipefail
cd "$(dirname "$0")/.."

script="$PWD/.devcontainer/scripts/dev-kubeconfig.sh"
[ -f "$script" ] || { echo "❌ missing $script" >&2; exit 1; }

scratch="$(mktemp -d "${TMPDIR:-/tmp}/dev-kubeconfig-check.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

fail() { echo "❌ dev-kubeconfig contract: $1" >&2; exit 1; }

# --- Case 1: outside any git checkout → hard refusal ----------------------------
mkdir -p "$scratch/norepo" "$scratch/home1"
out="$(cd "$scratch/norepo" && env -i PATH=/usr/bin:/bin HOME="$scratch/home1" bash "$script" 2>&1)" && rc=0 || rc=$?
[ "$rc" != "0" ] || fail "run outside a git repo must exit nonzero"
grep -q "Could not resolve the repository root" <<<"$out" \
  || fail "outside-repo refusal must name the cause (got: $out)"
[ ! -e "$scratch/home1/.kube" ] || fail "outside-repo refusal must not create the staging tree"

# --- Case 2: staging dir inside the repo tree → hard refusal --------------------
repo2="$scratch/repo"
mkdir -p "$repo2"
env -i PATH=/usr/bin:/bin HOME="$scratch" git init -q "$repo2"
out="$(cd "$repo2" && env -i PATH=/usr/bin:/bin HOME="$repo2/home" bash "$script" 2>&1)" && rc=0 || rc=$?
[ "$rc" != "0" ] || fail "staging dir inside the repo must exit nonzero"
grep -q "Staging directory" <<<"$out" \
  || fail "inside-repo refusal must name the staging dir (got: $out)"
grep -q "inside the repo tree" <<<"$out" \
  || fail "inside-repo refusal must explain the violation (got: $out)"
# The stage dirs are created (mode 700) before the check fires — pin that
# ordering side effect so a refactor cannot silently skip the chmod.
[ -d "$repo2/home/.kube/devcontainer/prod" ] || fail "stage dirs should exist by the time the inside-repo guard fires"

echo "✅ dev-kubeconfig contract: repo-root and staging-containment guards refuse correctly"
