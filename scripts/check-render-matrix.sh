#!/usr/bin/env bash
# Render every non-library chart from a pristine tree: no gitignored charts/
# directory (vendored dependencies) and no reused Helm state. This reproduces
# the exact failure mode of a clean CI checkout — a chart that only renders
# locally because its dependencies are vendored passes review and fails CI.
#
# Shared by CI (ci.yaml validate job) and local `just validate-render`.
#
# Usage: check-render-matrix.sh [worktree|ref:<git-rev>]
#   worktree (default): tracked + untracked-but-not-ignored files, i.e. what a
#                       commit would contain (use before committing)
#   ref:<rev>:          exactly the committed tree (what CI validates)
set -euo pipefail
cd "$(dirname "$0")/.."

mode="${1:-worktree}"
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

case "$mode" in
  worktree)
    git ls-files -z -co --exclude-standard | tar --null -T - -cf - | tar -C "$tmpdir" -xf -
    ;;
  ref:*)
    git archive "${mode#ref:}" | tar -C "$tmpdir" -xf -
    ;;
  *)
    echo "usage: $0 [worktree|ref:<git-rev>]" >&2
    exit 1
    ;;
esac

cd "$tmpdir"
# shellcheck source=./scripts/helm-repos.sh
source "./scripts/helm-repos.sh"
helm_repos_ensure

failed=0
rendered=0
for chart in apps/*/ platform/*/; do
  [ -f "${chart}Chart.yaml" ] || continue
  grep -q '^type: library' "${chart}Chart.yaml" && continue
  rendered=$((rendered + 1))

  # Lock-exact build (not update): mirrors what ArgoCD builds from the
  # committed Chart.lock, and fails loudly when Chart.yaml and Chart.lock
  # drift apart. `update` would silently heal the drift in the temp copy.
  # A chart declaring dependencies must commit a lockfile — `build` without
  # one silently degenerates to `update`.
  if grep -q '^dependencies:' "${chart}Chart.yaml" && [ ! -f "${chart}Chart.lock" ]; then
    echo "❌ ${chart}: declares dependencies but has no Chart.lock (run helm dependency update and commit it)"
    failed=1
    continue
  fi
  if ! helm dependency build "$chart" >/dev/null 2>&1; then
    echo "❌ ${chart}: helm dependency build failed (Chart.lock out of sync?)"
    failed=1
    continue
  fi

  extra=()
  case "$chart" in
    platform/velero/|platform/ts-operator/) extra=(--set s3.tailnetFqdn=s3-validate.invalid) ;;
  esac

  # --skip-schema-validation: immich vendors a bjw-s values schema with an
  # external $ref that Helm cannot resolve offline.
  if helm template "$(basename "$chart")" "$chart" \
      --skip-schema-validation "${extra[@]}" >/dev/null; then
    echo "✅ ${chart}"
  else
    echo "❌ ${chart}: helm template failed"
    failed=1
  fi
done

# Fail vacuously-passed runs: zero charts matched (wrong dir, renamed dirs).
if [ "$rendered" = "0" ]; then
  echo "❌ render matrix: no charts found under apps/*/ platform/*/"
  exit 1
fi

test "$failed" = "0" || exit 1
echo "✅ render matrix: OK ($rendered charts render without vendored deps)"
