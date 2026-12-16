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

  out_file="$tmpdir/render-out.yaml"
  err_file="$tmpdir/render.err"
  : > "$out_file"
  : > "$err_file"

  # --skip-schema-validation: immich vendors a bjw-s values schema with an
  # external $ref that Helm cannot resolve offline.
  # The default render must succeed AND be non-empty — output used to be
  # discarded, so a chart quietly rendering to nothing passed green.
  if ! helm template "$(basename "$chart")" "$chart" \
      --skip-schema-validation "${extra[@]}" > "$out_file" 2>"$err_file" || [ ! -s "$out_file" ]; then
    echo "❌ ${chart}: helm template failed or rendered empty"
    head -5 "$err_file" | sed 's/^/    /' || true
    failed=1
    continue
  fi

  # values-dev overlay render where the chart ships one: dev syncs these
  # values (ArgoCD values-dev), but until now only the gitops chart's dev
  # values were ever rendered in CI.
  if [ -f "${chart}values-dev.yaml" ]; then
    if ! helm template "$(basename "$chart")" "$chart" \
        --skip-schema-validation -f "${chart}values.yaml" -f "${chart}values-dev.yaml" \
        "${extra[@]}" > "$out_file" 2>"$err_file" || [ ! -s "$out_file" ]; then
      echo "❌ ${chart}: helm template with values-dev.yaml failed or rendered empty"
      head -5 "$err_file" | sed 's/^/    /' || true
      failed=1
      continue
    fi
  fi

  # Gate-leak guard: charts shipping CiliumNetworkPolicies must render ZERO
  # of them with ciliumNetworkPolicy.enabled=false. The hand-written
  # policies (monitoring grafana-database, ts-operator proxy-egress) are
  # gated by the same flag, so a leak here means a policy escaped the gate.
  if compgen -G "${chart}templates/cilium-networkpolic*.yaml" >/dev/null; then
    if ! helm template "$(basename "$chart")" "$chart" \
        --skip-schema-validation --set ciliumNetworkPolicy.enabled=false \
        "${extra[@]}" > "$out_file" 2>"$err_file"; then
      echo "❌ ${chart}: helm template (ciliumNetworkPolicy.enabled=false) failed"
      head -5 "$err_file" | sed 's/^/    /' || true
      failed=1
      continue
    fi
    if grep -q '^kind: CiliumNetworkPolicy' "$out_file"; then
      echo "❌ ${chart}: CiliumNetworkPolicy rendered with ciliumNetworkPolicy.enabled=false (gate leak)"
      failed=1
      continue
    fi
  fi

  echo "✅ ${chart}"
done

# Fail vacuously-passed runs: zero charts matched (wrong dir, renamed dirs).
if [ "$rendered" = "0" ]; then
  echo "❌ render matrix: no charts found under apps/*/ platform/*/"
  exit 1
fi

test "$failed" = "0" || exit 1
echo "✅ render matrix: OK ($rendered charts render without vendored deps)"
