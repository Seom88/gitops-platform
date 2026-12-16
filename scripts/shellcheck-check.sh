#!/usr/bin/env bash
# ShellCheck all repo shell scripts.
# Shared by CI (ci.yaml validate job) and local `just validate-scripts`.
# Local (default): soft-skips when shellcheck is not installed.
# CI: set SCRIPTS_STRICT=1 so a missing shellcheck fails the step.
set -euo pipefail
cd "$(dirname "$0")/.."

scripts=(
  bootstrap/init-gitops.sh
  bootstrap/init-sops.sh
  platform/vault/scripts/bootstrap-vault.sh
)
for f in scripts/*.sh; do [ -e "$f" ] && scripts+=("$f"); done
for f in .devcontainer/scripts/*.sh; do [ -e "$f" ] && scripts+=("$f"); done

if ! command -v shellcheck >/dev/null 2>&1; then
  if [ "${SCRIPTS_STRICT:-0}" = "1" ]; then
    echo "❌ shellcheck not found but SCRIPTS_STRICT=1 — install or fix the CI setup step" >&2
    exit 1
  fi
  echo "⚠️  shellcheck not found — skipping (install with: sudo apt install shellcheck / brew install shellcheck)"
  echo "   CI will still run shellcheck; local check is non-blocking"
  exit 0
fi

# Inventory assert: every tracked .sh in the repo must be covered above.
# A script added under a new tree (e.g. platform/<x>/scripts/) would
# otherwise escape shellcheck silently (pre-commit would catch it staged,
# CI would not). Only when git metadata is present (CI checkout / local repo).
if command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  uncovered=()
  while IFS= read -r f; do
    case " ${scripts[*]} " in
      *" $f "*) ;;
      *) uncovered+=("$f") ;;
    esac
  done < <(git ls-files '*.sh')
  if [ "${#uncovered[@]}" -gt 0 ]; then
    echo "❌ tracked shell script(s) not covered by shellcheck-check.sh inventory: ${uncovered[*]}" >&2
    echo "   Add them to the enumeration at the top of scripts/shellcheck-check.sh" >&2
    exit 1
  fi
fi

shellcheck --version
# -x: follow sourced files (source= directives resolve relative to repo root)
for s in "${scripts[@]}"; do
  echo "==> shellcheck $s"
  shellcheck -x "$s"
done
echo "✅ validate-scripts: OK"
