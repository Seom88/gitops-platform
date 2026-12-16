#!/usr/bin/env bash
# Init-sops contract: bootstrap/init-sops.sh fetches the SOPS age key from
# RustFS and applies every *.enc.yaml (velero FIRST — BSL credentials must
# land before anything else on a bare cluster). It runs only from
# `just secrets-apply` with real credentials, so its early guards and
# ordering had no coverage. Pins the guard/ordering subset with stubbed
# aws/sops/kubectl on PATH — invocation log + stub side effects only; the
# real *.enc.yaml files are never decrypted (the sops stub emits canned
# YAML) and nothing touches a cluster.
# Shared by CI (ci.yaml validate job) and local `just validate-init-sops`.
#
# Asserts:
#   - each required env var (S3_ENDPOINT, SOPS_AGE_KEY_FILE,
#     AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY) fails closed naming the
#     variable, before any aws call
#   - a *.enc.yaml planted under templates/ aborts AFTER the key fetch but
#     BEFORE any decrypt (placement guard ordering)
#   - happy path: aws key fetch uses the configured endpoint; decrypts run
#     velero-first and cover every repo *.enc.yaml; each file's namespace
#     is created when missing and the manifest applied; the age key file
#     is removed at the end (shred/rm)
set -euo pipefail
cd "$(dirname "$0")/.."

scratch="$(mktemp -d "${TMPDIR:-/tmp}/init-sops-check.XXXXXX")"
planted="apps/homepage/templates/stub-planted.enc.yaml"
planted_by_me=0
cleanup() {
  # Only remove the planted file when THIS run created it: the stale-file
  # refusal below must never delete a file left by an interrupted run.
  if [ "$planted_by_me" = "1" ]; then rm -f "$planted"; fi
  rm -rf "$scratch"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
stubbin="$scratch/bin"
mkdir -p "$stubbin"
log="$scratch/calls.log"
age_key="$scratch/age/key.txt"

cat > "$stubbin/aws" <<'EOS'
#!/usr/bin/env bash
printf 'aws %s\n' "$*" >> "${STUB_LOG:?}"
# aws s3 cp <src> <dest> --endpoint-url <url> --region <r> --no-verify-ssl
printf 'fake-age-key\n' > "$4"
EOS
cat > "$stubbin/sops" <<'EOS'
#!/usr/bin/env bash
printf 'sops %s\n' "$*" >> "${STUB_LOG:?}"
case "${2:-}" in
  *platform/velero/*) ns="velero" ;;
  *) ns="stubns" ;;
esac
printf 'metadata:\n  namespace: %s\ndata:\n  stub: present\n' "$ns"
EOS
cat > "$stubbin/kubectl" <<'EOS'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "${STUB_LOG:?}"
case "$*" in
  "get namespace "*) exit 1 ;;   # absent → the script must create it
  "apply -f "*) exit 0 ;;
esac
exit 0
EOS
chmod +x "$stubbin/aws" "$stubbin/sops" "$stubbin/kubectl"

fail() { echo "❌ init-sops contract: $1" >&2; exit 1; }

# A planted file left by a SIGKILLed run would abort the real secrets-apply
# via the templates guard — refuse to start over it instead of deleting or
# silently adopting a file this run did not plant.
if [ -e "$planted" ]; then
  fail "stale planted file $planted from an interrupted run — remove it and retry"
fi

full_env=(
  "S3_ENDPOINT=https://s3.stub.invalid"
  "SOPS_AGE_KEY_FILE=$age_key"
  "AWS_ACCESS_KEY_ID=stub-id"
  "AWS_SECRET_ACCESS_KEY=stub-secret"
)

# run_init <label> [VAR=val ...] — extra assignments override via env
# (later duplicates win in `env`). Prints the script exit code.
run_init() {
  local label="$1"; shift
  : > "$log"
  set +e
  env -i PATH="$stubbin:/usr/bin:/bin" STUB_LOG="$log" \
    "${full_env[@]}" "$@" \
    bash bootstrap/init-sops.sh >"$scratch/$label.log" 2>&1
  local rc=$?
  set -e
  echo "$rc"
}

# --- Case 1: each required env var fails closed before any aws call ----------
for var in S3_ENDPOINT SOPS_AGE_KEY_FILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; do
  rc="$(run_init "missing-$var" "$var=")"
  [ "$rc" != "0" ] || fail "$var empty must fail closed"
  grep -q "$var" "$scratch/missing-$var.log" \
    || fail "$var failure must name the variable (got: $(cat "$scratch/missing-$var.log"))"
  [ ! -s "$log" ] || fail "$var guard must fire before any aws/sops/kubectl call (got: $(cat "$log"))"
done

# --- Case 2: *.enc.yaml under templates/ aborts before any decrypt -----------
mkdir -p "$(dirname "$planted")"
printf 'stub: planted\n' > "$planted"
planted_by_me=1
rc="$(run_init templates-guard)"
[ "$rc" != "0" ] || fail "templates/ *.enc.yaml must abort the run"
grep -q "there are \*.enc.yaml in templates/" "$scratch/templates-guard.log" \
  || fail "templates guard must print its ::error:: (got: $(cat "$scratch/templates-guard.log"))"
grep -q "^aws s3 cp " "$log" || fail "key fetch must happen before the templates guard (pins current ordering)"
if grep -q "^sops decrypt" "$log"; then
  fail "no decrypt may run once the templates guard fires"
fi
rm -f "$planted"
planted_by_me=0

# --- Case 3: happy path — velero first, namespace ensure, apply all, cleanup -
rc="$(run_init happy)"
[ "$rc" = "0" ] || fail "stubbed happy path must succeed (got: $(cat "$scratch/happy.log"))"
grep -q -- "--endpoint-url https://s3.stub.invalid" "$log" \
  || fail "aws key fetch must use the configured S3_ENDPOINT"
grep -q -- "--no-verify-ssl" "$log" || fail "aws key fetch must keep --no-verify-ssl (tailnet FQDN cert)"

expected_files="$(find platform apps -name '*.enc.yaml' -not -path '*/templates/*' | sort)"
expected_count="$(printf '%s\n' "$expected_files" | grep -c .)"
[ "$expected_count" -gt 0 ] || fail "vacuous pass guard: repo has no *.enc.yaml outside templates/"
first_decrypt="$(grep '^sops decrypt' "$log" | head -1)"
case "$first_decrypt" in
  "sops decrypt platform/velero/sops/"*) ;;
  *) fail "velero secrets must decrypt FIRST (got first: $first_decrypt)" ;;
esac
decrypt_count="$(grep -c '^sops decrypt' "$log")"
[ "$decrypt_count" = "$expected_count" ] \
  || fail "decrypt count $decrypt_count != repo *.enc.yaml count $expected_count"
apply_count="$(grep -c '^kubectl apply -f ' "$log")"
[ "$apply_count" = "$expected_count" ] \
  || fail "kubectl apply count $apply_count != decrypt count $expected_count"
grep -q "^kubectl create namespace velero$" "$log" \
  || fail "missing velero namespace must be created before its secret applies"
grep -q "^kubectl create namespace stubns$" "$log" \
  || fail "missing namespaces from decrypted manifests must be created"
# Order, not just presence: velero is applied first, so its namespace must
# exist before the first apply (an apply-before-create regression would
# strand the BSL secret on a bare cluster).
ns_line="$(grep -n '^kubectl create namespace velero$' "$log" | head -1 | cut -d: -f1)"
first_apply="$(grep -n '^kubectl apply -f ' "$log" | head -1 | cut -d: -f1)"
if [ -z "$ns_line" ] || [ -z "$first_apply" ] || [ "$ns_line" -ge "$first_apply" ]; then
  fail "velero namespace must be created before the first kubectl apply (ns@$ns_line apply@$first_apply)"
fi
[ ! -e "$age_key" ] || fail "age key file must be shredded/removed when the script exits"

echo "✅ init-sops contract: env guards fail closed, templates guard ordering, velero-first apply pinned"
