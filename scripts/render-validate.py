#!/usr/bin/env python3
# Structural validation of one rendered manifest stream (invoked per chart
# by scripts/check-render-matrix.sh; negative-tested by
# scripts/check-render-validator-negatives.sh).
# Usage: render-validate.py <chart-label> <rendered-file>
# Exit 1 with one \u274c line per violation; exit 0 silently when clean.
# Rules (see check-render-matrix.sh header for rationale):
#   - every doc is a mapping with apiVersion/kind/metadata.name
#   - no unrendered Helm-shaped template syntax (PrometheusRule exempt)
#   - every container has an image
#   - apps/* labels only: Service selectors match a pod template in the
#     same render; StatefulSet serviceName and Ingress backends (incl.
#     defaultBackend) resolve to a Service in the same render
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
        default_backend = spec.get("defaultBackend")
        if isinstance(default_backend, dict) and isinstance(default_backend.get("service"), dict):
            svc = default_backend["service"].get("name")
            if isinstance(svc, str) and svc:
                ingress_refs.append((ident, svc))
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
