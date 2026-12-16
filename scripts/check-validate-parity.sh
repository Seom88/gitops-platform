#!/usr/bin/env bash
# Parity contract: the CI validate job (ci.yaml), the local `just validate`
# aggregate (justfile) and the sub-recipe list documented in docs/ci-cd.md
# must name the same checks. Order deliberately differs (justfile runs
# render before platform so lock mutations cannot mask drift; CI is
# pristine ref:HEAD) — so this asserts SETS, not sequence.
#
# Also asserts every `just <recipe>` named in a backtick span in living
# docs (README.md, docs/*.md excluding docs/adrs/ history) exists in the
# justfile — the `just status` vs `status-cluster` drift class.
# Shared by CI (ci.yaml validate job) and local `just validate-parity`.
# Pure text parsing (stdlib only): no cluster, credentials or network.
set -euo pipefail
cd "$(dirname "$0")/.."

python3 - << 'PY'
import re, sys
from pathlib import Path

errors = []

ci_text = Path(".github/workflows/ci.yaml").read_text()
just_text = Path("justfile").read_text()
cicd_text = Path("docs/ci-cd.md").read_text()

# CI: every ./scripts/<name>.sh a step runs.
ci_scripts = set(re.findall(r"\./scripts/([\w.-]+\.sh)", ci_text))

# justfile: recipe -> script for single-line validate-* recipes.
recipe_script = dict(re.findall(r"(?m)^validate-([\w-]+):\s*\n[ \t]+\./scripts/([\w.-]+\.sh)", just_text))

# justfile aggregate: names invoked from the `validate:` recipe block.
m = re.search(r"(?ms)^validate:\n(.*?)(?:\n[a-z][\w-]*:|\Z)", just_text)
if not m:
    print("❌ parity: could not locate the `validate:` aggregate recipe in justfile", file=sys.stderr)
    sys.exit(1)
aggregate = set(re.findall(r"@just (validate-[\w-]+)", m.group(1)))

unmapped = sorted(n for n in aggregate if n.removeprefix("validate-") not in recipe_script)
if unmapped:
    errors.append(f"aggregate recipes without a single-script body: {unmapped} (extend the parser or inline the script)")
just_scripts = {recipe_script[n.removeprefix("validate-")] for n in aggregate if n.removeprefix("validate-") in recipe_script}

if ci_scripts != just_scripts:
    errors.append(
        "CI validate scripts != just validate aggregate scripts\n"
        f"  CI only:   {sorted(ci_scripts - just_scripts)}\n"
        f"  just only: {sorted(just_scripts - ci_scripts)}"
    )

# docs/ci-cd.md must mention every aggregate sub-recipe by its just name.
mentioned = set(re.findall(r"just (validate-[\w-]+)", cicd_text))
missing_docs = sorted(aggregate - mentioned)
if missing_docs:
    errors.append(f"docs/ci-cd.md does not mention aggregate sub-recipe(s): {missing_docs}")

# Every `just <name>` in backticks in living docs must be a real recipe.
defined = set(re.findall(r"(?m)^([a-z][\w-]*):", just_text))
living = [Path("README.md")] + [p for p in Path("docs").glob("*.md")]
checked = 0
for path in living:
    for name in re.findall(r"`just ([a-z][\w-]*)`", path.read_text()):
        checked += 1
        if name not in defined:
            errors.append(f"{path}: `just {name}` is not a recipe in justfile")

if errors:
    for e in errors:
        print(f"❌ parity: {e}", file=sys.stderr)
    sys.exit(1)
print(f"✅ parity: CI scripts == just validate aggregate ({len(ci_scripts)} checks); "
      f"ci-cd.md mentions all {len(aggregate)} sub-recipes; {checked} documented `just` names resolve")
PY
