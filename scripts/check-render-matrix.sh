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

# Structural validation of one rendered manifest stream — the failure class
# ArgoCD would otherwise surface at sync time (a chart can render "OK" yet
# ship a doc the API server rejects, a Service selecting nothing, or an
# Ingress backend pointing at a Service that does not exist). Rules are
# deliberately shape-only invariants, true for every well-formed render:
#   - every doc is a mapping with apiVersion/kind/metadata.name
#   - no string value still contains unrendered Helm template syntax
#     ({{ .Values…, {{ template…, {{ if… — bare "{{" is NOT flagged:
#     PrometheusRule alert annotations and Grafana dashboards use {{ }}
#     legitimately at their own evaluation time)
#   - every container (incl. init/ephemeral, recursively) has an image
#   - apps/ only: every Service selector is matched by ≥1 pod-template
#     label set in the SAME render, and consumer references (StatefulSet
#     serviceName, Ingress backends) resolve to a Service in the same
#     render. platform/ is exempt from the cross-reference rules: its
#     charts legitimately front operator-created pods (Prometheus/Vault
#     CRs), system pods outside the render (coredns/etcd/kube-proxy), and
#     Services owned by other charts (ts-operator ingresses) — all valid
#     at sync time, so same-render resolution is not an invariant there.
validate_rendered() {
  python3 - "$1" "$2" <<'PY'
import re
import sys

try:
    import yaml
except ImportError:
    print(f"❌ {sys.argv[1]}: PyYAML not available (CI setup step installs it)")
    sys.exit(1)

chart, path = sys.argv[1], sys.argv[2]
errors = []
try:
    with open(path) as fh:
        raw_docs = [d for d in yaml.safe_load_all(fh) if d is not None]
except Exception as e:
    print(f"❌ {chart}: rendered YAML does not parse: {e}")
    sys.exit(1)

# Flatten List kinds defensively.
docs = []
for d in raw_docs:
    if isinstance(d, dict) and isinstance(d.get("items"), list) and str(d.get("kind", "")).endswith("List"):
        docs.extend(d["items"])
    else:
        docs.append(d)

def walk_strings(v):
    if isinstance(v, str):
        yield v
    elif isinstance(v, dict):
        for x in v.values():
            yield from walk_strings(x)
    elif isinstance(v, list):
        for x in v:
            yield from walk_strings(x)

def walk_dicts(v):
    if isinstance(v, dict):
        yield v
        for x in v.values():
            yield from walk_dicts(x)
    elif isinstance(v, list):
        for x in v:
            yield from walk_dicts(x)

def containers_of(doc):
    for d in walk_dicts(doc):
        for key in ("containers", "initContainers", "ephemeralContainers"):
            if isinstance(d.get(key), list):
                for c in d[key]:
                    yield c

pod_label_sets = []
service_names = set()
service_selectors = []   # (name, selector)
sts_refs = []            # (workload, serviceName)
ingress_refs = []        # (ingress, backend service name)

for doc in docs:
    if not isinstance(doc, dict):
        errors.append("rendered document is not a mapping")
        continue
    kind = doc.get("kind") if isinstance(doc.get("kind"), str) else "?"
    meta = doc.get("metadata") if isinstance(doc.get("metadata"), dict) else {}
    name = meta.get("name") if isinstance(meta.get("name"), str) else ""
    ident = f"{kind}/{name}" if name else kind
    for field in ("apiVersion", "kind"):
        if not isinstance(doc.get(field), str) or not doc.get(field):
            errors.append(f"{ident}: missing {field}")
    if not name:
        errors.append(f"{ident}: missing metadata.name")
    # PrometheusRule annotations are Go templates evaluated by Prometheus
    # itself ({{ $labels… }}, {{ with … }} are valid there) — exempt.
    if kind != "PrometheusRule":
        helm_leftover = re.compile(
            r"\{\{-?\s*(?:\$?\.|\b(?:template|include|required|tpl|if|range|with|block)\b)"
        )
        for s in walk_strings(doc):
            m = helm_leftover.search(s)
            if m:
                errors.append(f"{ident}: unrendered Helm template syntax {m.group(0)!r} in value {s[:80]!r}")
                break
    for c in containers_of(doc):
        if not isinstance(c, dict) or not isinstance(c.get("image"), str) or not c.get("image"):
            cname = c.get("name") if isinstance(c, dict) else "?"
            errors.append(f"{ident}: container {cname!r} has no image")
    spec = doc.get("spec") if isinstance(doc.get("spec"), dict) else {}
    # Pod-template labels: Deployment-like spec.template, CronJob nested path.
    label_sources = [spec.get("template")]
    job_tpl = spec.get("jobTemplate")
    if isinstance(job_tpl, dict):
        job_spec = job_tpl.get("spec") if isinstance(job_tpl.get("spec"), dict) else {}
        label_sources.append(job_spec.get("template"))
    for tpl in label_sources:
        if isinstance(tpl, dict):
            labels = (tpl.get("metadata") or {}).get("labels")
            if isinstance(labels, dict) and labels:
                pod_label_sets.append(labels)
    if kind == "Service" and name:
        service_names.add(name)
        sel = spec.get("selector")
        if isinstance(sel, dict) and sel:
            service_selectors.append((name, sel))
    if kind == "StatefulSet" and isinstance(spec.get("serviceName"), str):
        sts_refs.append((ident, spec["serviceName"]))
    if kind == "Ingress":
        for d in walk_dicts(doc):
            backend = d.get("backend")
            if isinstance(backend, dict) and isinstance(backend.get("service"), dict):
                svc = backend["service"].get("name")
                if isinstance(svc, str) and svc:
                    ingress_refs.append((ident, svc))

apps_only = chart.startswith("apps/")
for svc_name, sel in (service_selectors if apps_only else []):
    def matches(labels):
        return all(str(labels.get(k)) == str(v) for k, v in sel.items())
    if not any(matches(labels) for labels in pod_label_sets):
        errors.append(f"Service/{svc_name}: selector {sel} matches no pod template labels in this render")
for ident, svc in (sts_refs if apps_only else []):
    if svc not in service_names:
        errors.append(f"{ident}: serviceName {svc!r} has no Service in this render")
for ident, svc in (ingress_refs if apps_only else []):
    if svc not in service_names:
        errors.append(f"{ident}: backend Service {svc!r} has no Service in this render")

for e in errors:
    print(f"❌ {chart}: {e}")
sys.exit(1 if errors else 0)
PY
}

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
  if ! validate_rendered "$chart" "$out_file"; then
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
    if ! validate_rendered "$chart" "$out_file"; then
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
