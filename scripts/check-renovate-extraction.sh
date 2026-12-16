#!/usr/bin/env bash
# Renovate extraction-overlap contract: a dependency extracted by TWO
# managers on the same line (custom regex + built-in helm-values) silently
# never gets a branch — homepage v2.8.0->v2.10.0 was detected-but-never-
# proposed until Manager 1 was restricted to templates/ (2026-12-16).
# Pins the ownership split statically (no Renovate run, no network):
#   - regex managers matching `image:` must never match a values*.yaml
#     file (helm-values owns values; templates stay regex-owned)
#   - the CNPG `imageName:` regex manager is the ONE sanctioned exemption
#     (helm-values does not extract imageName:) — asserted by pattern, so
#     a future values-overlapping manager cannot sneak in under it
#   - immich chart (helmv3) stays enabled:false (maintainer decision)
#   - Postgres stays carved out of the automerging group: a postgres rule
#     AFTER the group rule must assign it a different groupName, or the
#     group freezes again (a group with any non-automerge dep never
#     automerges)
# Shared by CI (ci.yaml validate job) and local `just validate-renovate-extraction`.
set -euo pipefail
cd "$(dirname "$0")/.."

python3 - <<'PY'
import json, re, sys
from pathlib import Path

errors = []

def fail(msg):
    errors.append(msg)

def compile_pattern(p):
    # Renovate file patterns are regexes wrapped in /…/ delimiters.
    if isinstance(p, str) and len(p) >= 2 and p.startswith("/") and p.endswith("/"):
        p = p[1:-1]
    return re.compile(p)

def any_match(patterns, value):
    return any(compile_pattern(p).search(value) for p in patterns or [])

def pkg_matches(patterns, name):
    for p in patterns or []:
        if isinstance(p, str) and len(p) >= 2 and p.startswith("/") and p.endswith("/"):
            if compile_pattern(p).search(name):
                return True
        elif p == name:
            return True
    return False

cfg = json.loads(Path("renovate.json").read_text())
values_re = re.compile(r"^values.*\.ya?ml$")

repo_files = []
for root in ("platform", "apps"):
    repo_files += [str(p) for p in Path(root).rglob("*.yaml")]
    repo_files += [str(p) for p in Path(root).rglob("*.yml")]

managers = cfg.get("customManagers") or []
for mgr in managers:
    pats = mgr.get("managerFilePatterns") or []
    matched = sorted(f for f in repo_files if any_match(pats, f))
    match_strings = " ".join(mgr.get("matchStrings") or [])
    is_imagename = "imageName:" in match_strings
    is_image = ("image:" in match_strings) and not is_imagename
    desc = mgr.get("description", mgr.get("customType", "?"))[:60]
    hit_values = [f for f in matched if values_re.match(Path(f).name)]
    if is_image and hit_values:
        fail(
            f"regex manager '{desc}' matches values file(s) {hit_values} — helm-values owns "
            f"values.yaml; double extraction on the same line silently kills branch creation "
            f"(homepage 2026-12-16). Restrict it to templates/."
        )
    if is_imagename:
        # Sanctioned exemption (CNPG imageName in values files): valid only
        # while EVERY matchString targets imageName: lines — the moment one
        # matches plain image: lines it re-enters helm-values territory.
        # (File patterns matching values files without imageName: lines are
        # harmless: no matchString hit, no extraction, no overlap.)
        for s in mgr.get("matchStrings") or []:
            if not s.lstrip().startswith("imageName:"):
                fail(f"imageName manager matches non-imageName lines: {s[:80]!r} — exemption revoked")
    if is_image:
        # Templates-side sanity: matched files outside templates/ are suspect.
        stray = [f for f in matched if "/templates/" not in f and not values_re.match(Path(f).name)]
        if stray:
            fail(f"regex manager '{desc}' matches non-template, non-values file(s): {stray}")

rules = cfg.get("packageRules") or []

# Immich chart disabled (helmv3 only; app images via helm-values untouched).
immich_disabled = False
for r in rules:
    if r.get("enabled") is False and pkg_matches(r.get("matchPackageNames"), "immich"):
        mgrs = r.get("matchManagers") or ["helmv3"]
        if "helmv3" in mgrs:
            immich_disabled = True
if not immich_disabled:
    fail("immich chart (helmv3) must stay enabled:false — no matching packageRule found "
         "(pinDigests:false does NOT disable updates)")

# Postgres carved out of the automerge group (rule order matters).
group_idx = next((i for i, r in enumerate(rules) if r.get("groupSlug") == "all-non-major"), None)
if group_idx is None:
    fail("all-non-major group rule (groupSlug=all-non-major) not found — grouping contract changed, update this check")
else:
    group_name = rules[group_idx].get("groupName")
    carved = any(
        i > group_idx
        and pkg_matches(r.get("matchPackageNames"), "ghcr.io/cloudnative-pg/postgresql")
        and r.get("groupName") not in (None, group_name)
        and r.get("automerge") is False
        for i, r in enumerate(rules)
    )
    if not carved:
        fail("Postgres must have a manual-group rule AFTER the all-non-major group rule "
             "(different groupName + automerge:false); inside the group it freezes automerge for everyone")
    for r in rules:
        if r.get("automerge") is False and r.get("groupName") == group_name:
            fail(f"non-automerge rule inside automerge group '{group_name}': {r.get('description', '')[:60]}")

if errors:
    for e in errors:
        print(f"❌ renovate-extraction: {e}", file=sys.stderr)
    sys.exit(1)
print("✅ renovate-extraction: no manager overlap on values files, immich chart disabled, postgres group carve-out intact")
PY
