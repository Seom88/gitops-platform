#!/usr/bin/env bash
# Negative contract-schema tests: the per-app contract validator
# (scripts/check-app-contracts.sh) must REJECT malformed contracts —
# unknown keys, app/stem mismatches and wrong types are what make typos
# fail loudly instead of silently disabling a guard (tests/contracts/
# README.md). A validator that accepted everything would pass the positive
# suite forever, so this feeds mutated copies of the real contracts (via
# CONTRACTS_DIR) and asserts each rejection plus its message, anchored by
# a green baseline run over the unmutated copies.
# Shared by CI (ci.yaml validate job) and local `just validate-contract-negatives`.
# No cluster: renders run from a pristine temp copy like the parent check.
set -euo pipefail
cd "$(dirname "$0")/.."

scratch="$(mktemp -d "${TMPDIR:-/tmp}/contract-negatives.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
contracts="$scratch/contracts"

fail() { echo "❌ contract-negatives: $1" >&2; exit 1; }

reset_contracts() {
  rm -rf "$contracts"
  mkdir -p "$contracts"
  cp tests/contracts/*.yaml "$contracts"/
}

run_validator() {
  CONTRACTS_DIR="$contracts" ./scripts/check-app-contracts.sh >"$scratch/$1.log" 2>&1
}

expect_reject() {
  local label="$1" needle="$2"
  if run_validator "$label"; then
    fail "$label: malformed contract was ACCEPTED (expected rejection)"
  fi
  grep -qF "$needle" "$scratch/$label.log" \
    || fail "$label: rejection lacks expected message '$needle' (got: $(head -3 "$scratch/$label.log" | tr '\n' ' '))"
}

# --- Baseline: unmutated copies pass (anchors the negatives below) -----------
reset_contracts
run_validator baseline || { cat "$scratch/baseline.log" >&2; fail "baseline: unmutated contracts must pass via CONTRACTS_DIR override"; }

# --- Case 1: unknown top-level key --------------------------------------------
reset_contracts
printf '\nbogus_key: true\n' >> "$contracts/homepage.yaml"
expect_reject unknown-key "unknown key 'bogus_key'"

# --- Case 2: app field does not match the file stem ----------------------------
reset_contracts
sed -i.bak 's/^app: homepage/app: nothome/' "$contracts/homepage.yaml"; rm -f "$contracts/homepage.yaml.bak"
expect_reject app-mismatch "app must be 'homepage'"

# --- Case 3: schema_validation is a string, not a bool -------------------------
reset_contracts
sed -i.bak 's/schema_validation: true/schema_validation: "yes"/' "$contracts/homepage.yaml"; rm -f "$contracts/homepage.yaml.bak"
expect_reject schema-type "render.schema_validation must be true/false"

# --- Case 4: render.contains needle with a comma (CSV-breaking) ----------------
reset_contracts
sed -i.bak 's/"port: 3000"/"port: 3000,3001"/' "$contracts/homepage.yaml"; rm -f "$contracts/homepage.yaml.bak"
expect_reject contains-comma "render.contains must be a list of non-empty substrings without commas"

# --- Case 5: chart path is not a token (contains a space) ----------------------
reset_contracts
sed -i.bak 's|chart: apps/homepage|chart: "apps/my chart"|' "$contracts/homepage.yaml"; rm -f "$contracts/homepage.yaml.bak"
expect_reject chart-token "chart must be a non-empty repo-relative path without spaces/commas"

# --- Case 6: image_from_values key missing from every values file ------------
reset_contracts
sed -i.bak 's/image_from_values: image/image_from_values: no_such_key/' "$contracts/homepage.yaml"; rm -f "$contracts/homepage.yaml.bak"
expect_reject image-from-values-missing "render.image_from_values key 'no_such_key' not found"

echo "✅ contract-negatives: baseline passes, 6 malformed-contract classes rejected with their messages"
