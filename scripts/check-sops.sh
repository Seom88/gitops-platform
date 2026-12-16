#!/usr/bin/env bash
# SOPS placement contract: every *.enc.yaml in the tree must match a
# creation_rule in .sops.yaml (a stray file outside sops/ would otherwise
# be applied silently by bootstrap/init-sops.sh, whose only guard is the
# runtime templates/ check behind aws/sops/kubectl + credentials).
# Shared by CI (ci.yaml validate job) and local `just validate-sops`.
# Filenames only — no keys, no cluster, no network.
set -euo pipefail
cd "$(dirname "$0")/.."

python3 - << 'PY'
import re, sys
from pathlib import Path

try:
    import yaml
except ImportError:
    print("❌ check-sops: PyYAML not available (CI setup step installs it)", file=sys.stderr)
    sys.exit(1)

rules_doc = yaml.safe_load(Path(".sops.yaml").read_text())
rules = rules_doc.get("creation_rules") or []
if not rules:
    print("❌ check-sops: .sops.yaml declares no creation_rules", file=sys.stderr)
    sys.exit(1)

patterns = []
recipients = set()
for rule in rules:
    pat = rule.get("path_regex", "")
    age = rule.get("age", "")
    if not pat or not age:
        print(f"❌ check-sops: creation_rule missing path_regex/age: {rule!r}", file=sys.stderr)
        sys.exit(1)
    # SOPS anchors path_regex at the start; our rules also end with $.
    patterns.append(pat[:-1] if pat.endswith("$") else pat)
    recipients.update(a.strip() for a in str(age).split(",") if a.strip())
if len(recipients) != 1:
    print(f"❌ check-sops: creation_rules must share exactly one age recipient, found {sorted(recipients)}", file=sys.stderr)
    sys.exit(1)

files = sorted(
    str(p) for p in Path(".").rglob("*.enc.yaml")
    if ".git" not in p.parts and "charts" not in p.parts
)
if not files:
    print("❌ check-sops: no *.enc.yaml files found (vacuous pass guard)", file=sys.stderr)
    sys.exit(1)

errors = 0
for f in files:
    if "/templates/" in f:
        print(f"❌ check-sops: {f} lives in templates/ (SOPS files belong in <chart>/sops/)")
        errors += 1
    elif "/sops/" not in f:
        print(f"❌ check-sops: {f} is not under a sops/ directory")
        errors += 1
    elif not any(re.fullmatch(p, f) for p in patterns):
        print(f"❌ check-sops: {f} matches no creation_rule path_regex in .sops.yaml")
        errors += 1
if errors:
    sys.exit(1)
print(f"✅ check-sops: {len(files)} encrypted files match .sops.yaml creation_rules ({len(patterns)} rules, 1 recipient)")
PY
