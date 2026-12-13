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

# Auto-discovery: every chart whose values.yaml enables
# ciliumNetworkPolicy.ingress.scrape is a consumer of the pair, so a new app is
# covered without editing this script (that hardcoded list is how longhorn,
# trivy-operator and velero drifted out of the gate).
pairs="$tmpdir/pairs.tsv"
python3 - > "$pairs" <<'PY' || fail "policy pairs: could not discover scrape consumers"
import glob
import os
import sys

import yaml

seen = set()
for path in sorted(glob.glob("apps/*/values.yaml") + glob.glob("platform/*/values.yaml")):
    chart = os.path.dirname(path)
    with open(path) as fh:
        values = yaml.safe_load(fh) or {}
    cnp = values.get("ciliumNetworkPolicy") or {}
    scrape = (cnp.get("ingress") or {}).get("scrape") or {}
    # values-dev tripwire: discovery renders values.yaml (prod). If a dev
    # overlay ever touches the scrape block or disables the trio, fail
    # loudly instead of silently not covering the dev variant — extend
    # this script to render the overlay rather than weakening the gate.
    dev_path = os.path.join(os.path.dirname(path), "values-dev.yaml")
    if os.path.exists(dev_path):
        with open(dev_path) as fh:
            dev_cnp = (yaml.safe_load(fh) or {}).get("ciliumNetworkPolicy") or {}
        dev_scrape = (dev_cnp.get("ingress") or {}).get("scrape")
        if dev_scrape is not None or dev_cnp.get("enabled") is False:
            print(f"❌ {chart}: values-dev.yaml overrides ciliumNetworkPolicy scrape/enabled — extend check-policy-pairs.sh to render the dev variant", file=sys.stderr)
            sys.exit(1)
    if not cnp.get("enabled") or not scrape.get("enabled"):
        continue
    if not cnp.get("namespace"):
        print(f"❌ {chart}: ciliumNetworkPolicy.namespace is required", file=sys.stderr)
        sys.exit(1)
    # An enabled scrape with no ports renders UNRESTRICTED (cilium-policy-lib
    # only emits toPorts when ports is set) — that must never pass silently.
    if not scrape.get("ports"):
        print(f"❌ {chart}: ingress.scrape.enabled but no ports declared (would render unrestricted)", file=sys.stderr)
        sys.exit(1)
    # Render output is keyed by chart basename ($tmpdir/<name>.yaml), so a
    # basename shared by apps/ and platform/ would silently overwrite.
    base = os.path.basename(chart)
    if base in seen:
        print(f"❌ {chart}: duplicate chart basename '{base}' — pairs render files would collide", file=sys.stderr)
        sys.exit(1)
    seen.add(base)
    templates = sorted(glob.glob(os.path.join(chart, "templates", "cilium-networkpolic*.yaml")))
    if len(templates) != 1:
        print(f"❌ {chart}: expected exactly one templates/cilium-networkpolic*.yaml, found {templates}", file=sys.stderr)
        sys.exit(1)
    ports = [str(p) for p in scrape.get("ports") or []]
    print("\t".join((os.path.basename(chart), chart, cnp["namespace"], os.path.basename(templates[0]), ",".join(ports))))
PY

render monitoring platform/monitoring monitoring templates/cilium-networkpolicies.yaml > "$tmpdir/monitoring.yaml"
while IFS=$'\t' read -r name chart ns template _ports; do
  [ -n "$name" ] || continue
  extra=()
  case "$chart/" in
    platform/velero/|platform/ts-operator/) extra=(--set s3.tailnetFqdn=s3-validate.invalid) ;;
  esac
  render "$name" "$chart" "$ns" "templates/$template" "${extra[@]}" > "$tmpdir/$name.yaml"
done < "$pairs"

python3 - "$tmpdir" "$pairs" <<'PY' || fail "policy pair drift: app scrape ingress ports not covered by monitoring cluster egress"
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

# 2) each discovered consumer: ingress rules whose fromEndpoints is the monitoring ns.
rows = [line.split("\t") for line in Path(sys.argv[2]).read_text().splitlines() if line]
if not rows:
    print("❌ no chart declares ciliumNetworkPolicy.ingress.scrape — nothing to pair", file=sys.stderr)
    sys.exit(1)

drift = False
for row in rows:
    name = row[0]
    expected_ns = row[2] if len(row) > 2 else None
    expected = expand(filter(None, (row[4] if len(row) > 4 else "").split(",")))
    f = f"{name}.yaml"
    scraped = set()
    unrestricted = False
    found = False
    for d in docs(f):
        if d.get("kind") != "CiliumNetworkPolicy":
            continue
        # A policy rendered into the wrong namespace allows nothing in the
        # declared one, even if its rules look right.
        if expected_ns and (d.get("metadata") or {}).get("namespace") != expected_ns:
            print(f"❌ {name}: policy {(d.get('metadata') or {}).get('name')} namespace {(d.get('metadata') or {}).get('namespace')!r} != declared {expected_ns!r}", file=sys.stderr)
            drift = True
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
    if unrestricted and expected:
        print(f"❌ {name}: scrape ingress is unrestricted (no toPorts) but values declare ports {sorted(expected)}", file=sys.stderr)
        drift = True
        continue
    missing_render = sorted(expected - scraped)
    if missing_render:
        print(f"❌ {name}: values declare scrape ports {missing_render} but the render does not allow them", file=sys.stderr)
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