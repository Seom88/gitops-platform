#!/usr/bin/env bash
# Enforce the "Prometheus scrapes apps" pair (ADR-014).
# Shared by CI (ci.yaml validate job) and local `just validate-policy-pairs`.
#
# Why this exists: the scrape flow is declared on BOTH sides and drifted once
# already (monitoring clusterPorts gained 8000/443). Each consumer chart allows
# ingress from the monitoring namespace on its scrape ports; the monitoring
# chart allows egress to `toEntities: [cluster]` on its clusterPorts. Cilium
# denies are silent — a port allowed on one side only means Prometheus gets no
# data with no error anywhere. The check renders both sides and asserts every
# app scrape port is covered by the monitoring cluster egress allowlist
# (ranges like 9962-9966 are expanded).
set -euo pipefail
cd "$(dirname "$0")/.."

fail() {
  if [ -n "${GITHUB_ACTIONS:-}" ]; then
    echo "::error::$1"
  else
    echo "❌ $1" >&2
  fi
  exit 1
}

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

# shellcheck source=./scripts/helm-repos.sh
source "$(dirname "$0")/helm-repos.sh"

# Render only the policy template of each chart (helm template <release> <chart> -n <ns>).
# Vendored deps are gitignored, so build them on demand: CI checks out without
# charts/ and only lints platform/*, which would otherwise make this step fail on
# apps/* (and on the cilium-policy-lib dependency) before the check itself runs.
# --skip-schema-validation: immich vendors a bjw-s values schema with an external
# $ref that Helm cannot resolve offline.
render() {
  local release="$1" chart="$2" ns="$3" template="$4"
  shift 4
  if [ ! -d "$chart/charts" ]; then
    helm_repos_ensure
    helm dependency update "$chart" >/dev/null 2>&1 \
      || helm dependency build "$chart" >/dev/null 2>&1 \
      || true # helm template below fails loudly if the deps are still missing
  fi
  helm template "$release" "$chart" -n "$ns" --show-only "$template" \
    --skip-schema-validation "$@"
}

render monitoring platform/monitoring monitoring templates/cilium-networkpolicies.yaml > "$tmpdir/monitoring.yaml"
render nextcloud apps/nextcloud nextcloud templates/cilium-networkpolicies.yaml > "$tmpdir/nextcloud.yaml"
render immich apps/immich immich templates/cilium-networkpolicies.yaml > "$tmpdir/immich.yaml"
render kepler platform/kepler kepler templates/cilium-networkpolicy.yaml > "$tmpdir/kepler.yaml"
render rancher platform/rancher cattle-system templates/cilium-networkpolicies.yaml > "$tmpdir/rancher.yaml"
render longhorn platform/longhorn longhorn-system templates/cilium-networkpolicies.yaml > "$tmpdir/longhorn.yaml"
render trivy-operator platform/trivy-operator trivy-system templates/cilium-networkpolicies.yaml > "$tmpdir/trivy-operator.yaml"
render velero platform/velero velero templates/cilium-networkpolicies.yaml \
  --set s3.tailnetFqdn=s3-validate.invalid > "$tmpdir/velero.yaml"

python3 - "$tmpdir" <<'PY' || fail "policy pair drift: app scrape ingress ports not covered by monitoring cluster egress"
import sys
from pathlib import Path

import yaml

tmp = Path(sys.argv[1])
NS_LABEL = "k8s:io.kubernetes.pod.namespace"


def docs(name):
    with (tmp / name).open() as fh:
        return [d for d in yaml.safe_load_all(fh) if d]


def expand(ports):
    """TCP port strings -> int set; expands ranges like 9962-9966."""
    out = set()
    for p in ports:
        s = str(p)
        if "-" in s:
            lo, hi = s.split("-", 1)
            out.update(range(int(lo), int(hi) + 1))
        else:
            out.add(int(s))
    return out


def rule_ports(rule):
    ports = set()
    for tp in rule.get("toPorts") or []:
        for p in tp.get("ports") or []:
            ports |= expand([p["port"]])
    return ports


# 1) monitoring: egress ports allowed to the cluster entity (the scrape allowlist).
cluster = set()
for d in docs("monitoring.yaml"):
    if d.get("kind") != "CiliumNetworkPolicy":
        continue
    for rule in d.get("spec", {}).get("egress") or []:
        if "cluster" in (rule.get("toEntities") or []):
            cluster |= rule_ports(rule)
if not cluster:
    print("❌ monitoring: no egress rule toEntities: [cluster] — nothing can be scraped", file=sys.stderr)
    sys.exit(1)

# 2) each consumer chart: ingress rules whose fromEndpoints is the monitoring ns.
charts = (
    ("nextcloud", "nextcloud.yaml"),
    ("immich", "immich.yaml"),
    ("kepler", "kepler.yaml"),
    ("rancher", "rancher.yaml"),
    ("longhorn", "longhorn.yaml"),
    ("trivy-operator", "trivy-operator.yaml"),
    ("velero", "velero.yaml"),
)
drift = False
for name, f in charts:
    scraped = set()
    unrestricted = False
    found = False
    for d in docs(f):
        if d.get("kind") != "CiliumNetworkPolicy":
            continue
        for rule in d.get("spec", {}).get("ingress") or []:
            fe = rule.get("fromEndpoints") or []
            if any((e.get("matchLabels") or {}).get(NS_LABEL) == "monitoring" for e in fe):
                found = True
                if not rule.get("toPorts"):
                    unrestricted = True  # no toPorts -> any port matches
                else:
                    scraped |= rule_ports(rule)
    if not found:
        print(f"❌ {name}: no ingress rule allows scraping from monitoring", file=sys.stderr)
        drift = True
        continue
    missing = sorted(p for p in scraped if p not in cluster)
    if missing:
        print(f"❌ {name}: scrape ports {sorted(scraped)} not in monitoring cluster egress — missing {missing}", file=sys.stderr)
        drift = True
    else:
        note = " (unrestricted)" if unrestricted else ""
        print(f"✅ {name}: scrape ports {sorted(scraped)}{note} ⊆ monitoring cluster egress ({len(cluster)} ports)")

sys.exit(1 if drift else 0)
PY

echo "✅ Policy pairs: OK (app scrape ingress ⊆ monitoring cluster egress)"