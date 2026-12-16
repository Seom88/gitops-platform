#!/usr/bin/env bash
# Render-validator negatives: scripts/render-validate.py (invoked per chart
# by check-render-matrix.sh) must REJECT the failure shapes ArgoCD would
# surface at sync time. Positive coverage comes from the real charts in
# the matrix; this feeds mutated fixture renders through the exact same
# code path and asserts each rejection (plus the platform/ exemption and
# the PrometheusRule {{ }} carve-out as pinned passes).
# Shared by CI (ci.yaml validate job) and local `just validate-render-negatives`.
# No cluster, no helm: fixtures are hand-written rendered YAML in scratch.
set -euo pipefail
cd "$(dirname "$0")/.."

validator="scripts/render-validate.py"
[ -f "$validator" ] || { echo "❌ missing $validator" >&2; exit 1; }

scratch="$(mktemp -d "${TMPDIR:-/tmp}/render-validator-negatives.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

fail() { echo "❌ render-validator negatives: $1" >&2; exit 1; }

expect_pass() {
  local label="$1" chart="$2"
  python3 "$validator" "$chart" "$scratch/$label.yaml" >"$scratch/$label.log" 2>&1 \
    || { cat "$scratch/$label.log" >&2; fail "$label: expected PASS for $chart"; }
}

expect_reject() {
  local label="$1" chart="$2" needle="$3"
  if python3 "$validator" "$chart" "$scratch/$label.yaml" >"$scratch/$label.log" 2>&1; then
    fail "$label: mutated render was ACCEPTED for $chart (expected rejection)"
  fi
  grep -qF "$needle" "$scratch/$label.log" \
    || fail "$label: rejection lacks expected message '$needle' (got: $(cat "$scratch/$label.log"))"
}

deployment_and_service() {
  cat <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: fixture
spec:
  template:
    metadata:
      labels:
        app.kubernetes.io/name: fixture
    spec:
      containers:
        - name: main
          image: example.invalid/fixture:v1
---
apiVersion: v1
kind: Service
metadata:
  name: fixture
spec:
  selector:
    app.kubernetes.io/name: fixture
YAML
}

# --- Baseline: well-formed mini render passes for an app chart -----------------
deployment_and_service > "$scratch/baseline.yaml"
expect_pass baseline "apps/fixture/"

# --- Case 1: missing metadata.name (first name line only) -------------------------
deployment_and_service | awk 'BEGIN{d=0} !d && /^  name: fixture$/{d=1; next} {print}' > "$scratch/no-name.yaml"
expect_reject no-name "apps/fixture/" "missing metadata.name"

# --- Case 2: container without image ---------------------------------------------
deployment_and_service | sed '/image: example.invalid/d' > "$scratch/no-image.yaml"
expect_reject no-image "apps/fixture/" "has no image"

# --- Case 3: unrendered Helm syntax survives --------------------------------------
deployment_and_service | sed 's|image: example.invalid/fixture:v1|image: "{{ .Values.image }}"|' > "$scratch/unrendered.yaml"
expect_reject unrendered "apps/fixture/" "unrendered Helm template syntax"

# --- Case 4: apps/ Service selector typo (no endpoints after sync) ----------------
# Selector lines indent by 4; pod-template label lines by 8 — anchor on that
# so only the Service selector is mutated.
deployment_and_service | sed 's|^    app.kubernetes.io/name: fixture|    app.kubernetes.io/name: fixtur|' > "$scratch/bad-selector.yaml"
expect_reject bad-selector "apps/fixture/" "matches no pod template labels"

# --- Case 5: apps/ Ingress defaultBackend dangling --------------------------------
{ deployment_and_service; cat <<'YAML'
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: fixture
spec:
  defaultBackend:
    service:
      name: missing-svc
      port:
        number: 80
YAML
} > "$scratch/dangling-ingress.yaml"
expect_reject dangling-ingress "apps/fixture/" "backend Service 'missing-svc'"

# --- Case 6: apps/ StatefulSet serviceName dangling --------------------------------
{ deployment_and_service; cat <<'YAML'
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: fixture-db
spec:
  serviceName: missing-headless
  template:
    metadata:
      labels:
        app.kubernetes.io/name: fixture-db
    spec:
      containers:
        - name: db
          image: example.invalid/db:v1
YAML
} > "$scratch/dangling-sts.yaml"
expect_reject dangling-sts "apps/fixture/" "serviceName 'missing-headless'"

# --- Case 7: platform/ exemption — selector to operator-created pods passes --------
cat > "$scratch/platform-exempt.yaml" <<'YAML'
apiVersion: v1
kind: Service
metadata:
  name: external-system
spec:
  selector:
    k8s-app: kube-dns
YAML
expect_pass platform-exempt "platform/fixture/"

# --- Case 8: PrometheusRule {{ }} annotations pass (runtime templating) -------------
cat > "$scratch/prom-rule.yaml" <<'YAML'
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: fixture-rule
spec:
  groups:
    - name: fixture
      rules:
        - alert: FixtureDown
          annotations:
            summary: "Pod {{ $labels.pod }} is down"
YAML
expect_pass prom-rule "platform/fixture/"

echo "✅ render-validator negatives: baseline + platform/prometheus exemptions pass, 6 mutated renders rejected"
