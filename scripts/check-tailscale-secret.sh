#!/usr/bin/env bash
# Tailscale-secret contract: scripts/tailscale-secret.sh writes the
# operator OAuth Secret and restarts the operator. It only runs locally
# (just secrets-apply; CI holds no cluster credentials), so its guard and
# fallback logic had no coverage at all. Pins with a stubbed `kubectl` on
# PATH — invocation log only, no cluster.
# Shared by CI (ci.yaml validate job) and local `just validate-tailscale-secret`.
#
# Asserts:
#   - missing or placeholder ("...") credentials skip with exit 0 and make
#     zero kubectl calls (each var independently)
#   - valid credentials create the tailscale namespace when absent, apply
#     the operator-oauth Secret with both literals, and restart the
#     primary deployment (tailscale-operator) WITHOUT trying the fallback
#   - when the primary rollout restart fails, the fallback deployment
#     (operator) is restarted instead
set -euo pipefail
cd "$(dirname "$0")/.."

scratch="$(mktemp -d "${TMPDIR:-/tmp}/tailscale-secret-check.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
stubbin="$scratch/bin"
mkdir -p "$stubbin"
log="$scratch/kubectl.log"

cat > "$stubbin/kubectl" <<'EOS'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "${KUBECTL_STUB_LOG:?}"
case "$*" in
  "get namespace tailscale") [ "${STUB_NS_EXISTS:-0}" = "1" ] && exit 0 || exit 1 ;;
  "create namespace tailscale") exit 0 ;;
  "create secret generic operator-oauth"*) echo "kind: Secret"; exit 0 ;;
  "apply -f -") cat >/dev/null; exit 0 ;;
  "rollout restart deployment/tailscale-operator -n tailscale")
    [ "${STUB_ROLLOUT_PRIMARY_FAILS:-0}" = "1" ] && exit 1 || exit 0 ;;
  "rollout restart deployment/operator -n tailscale") exit 0 ;;
esac
exit 0
EOS
chmod +x "$stubbin/kubectl"

fail() { echo "❌ tailscale-secret contract: $1" >&2; exit 1; }

# run_case <id> <secret> <expected-exit-0-always> — creds via env -i so the
# ambient environment can never leak real values into the cases.
# Extra env assignments are passed through "$@" before the script path.
run_extra=()
run_case() {
  : > "$log"
  env -i PATH="$stubbin:/usr/bin:/bin" KUBECTL_STUB_LOG="$log" \
    "${run_extra[@]}" bash scripts/tailscale-secret.sh >"$scratch/$1.log" 2>&1
}

expect_skip() {
  grep -q "no valid credentials" "$scratch/$1.log" \
    || fail "$1: expected the no-credentials skip message (got: $(cat "$scratch/$1.log"))"
  [ ! -s "$log" ] || fail "$1: skip path must make zero kubectl calls (got: $(cat "$log"))"
}

# --- Case 1: both credentials unset ------------------------------------------
run_extra=(); run_case no-creds; expect_skip no-creds

# --- Case 2: placeholder id ---------------------------------------------------
run_extra=(K8S_TS_OAUTH_CLIENT_ID="..." K8S_TS_OAUTH_SECRET=real-shaped)
run_case placeholder-id; expect_skip placeholder-id

# --- Case 3: only the secret set ----------------------------------------------
run_extra=(K8S_TS_OAUTH_CLIENT_ID= K8S_TS_OAUTH_SECRET=real-shaped)
run_case id-empty; expect_skip id-empty

# --- Case 3b: placeholder secret (guard must be independent per variable) -----
run_extra=(K8S_TS_OAUTH_CLIENT_ID=tsid-stub K8S_TS_OAUTH_SECRET="...")
run_case placeholder-secret; expect_skip placeholder-secret

# --- Case 3c: empty secret ------------------------------------------------------
run_extra=(K8S_TS_OAUTH_CLIENT_ID=tsid-stub K8S_TS_OAUTH_SECRET=)
run_case secret-empty; expect_skip secret-empty

# --- Case 4: valid credentials, namespace absent, primary restart works -------
run_extra=(K8S_TS_OAUTH_CLIENT_ID=tsid-stub K8S_TS_OAUTH_SECRET=tssecret-stub STUB_NS_EXISTS=0 STUB_ROLLOUT_PRIMARY_FAILS=0)
run_case valid; grep -q "Secret tailscale/operator-oauth ready" "$scratch/valid.log" \
  || fail "valid: expected the ready message (got: $(cat "$scratch/valid.log"))"
grep -q "^kubectl create namespace tailscale$" "$log" \
  || fail "valid: absent namespace must be created (log: $(cat "$log"))"
grep -q -- "--from-literal=client_id=tsid-stub" "$log" \
  || fail "valid: client_id literal not passed to kubectl create secret"
grep -q -- "--from-literal=client_secret=tssecret-stub" "$log" \
  || fail "valid: client_secret literal not passed to kubectl create secret"
grep -q "^kubectl apply -f -$" "$log" || fail "valid: secret manifest must be applied via kubectl apply -f -"
grep -q "^kubectl rollout restart deployment/tailscale-operator -n tailscale$" "$log" \
  || fail "valid: primary deployment must be rollout-restarted"
if grep -q "rollout restart deployment/operator" "$log"; then
  fail "valid: fallback deployment must NOT be restarted when the primary succeeds"
fi

# --- Case 5: primary restart fails → fallback deployment ----------------------
run_extra=(K8S_TS_OAUTH_CLIENT_ID=tsid-stub K8S_TS_OAUTH_SECRET=tssecret-stub STUB_NS_EXISTS=1 STUB_ROLLOUT_PRIMARY_FAILS=1)
run_case fallback
if grep -q "^kubectl create namespace tailscale$" "$log"; then
  fail "fallback: existing namespace must not be recreated"
fi
grep -q "^kubectl rollout restart deployment/operator -n tailscale$" "$log" \
  || fail "fallback: operator deployment must be restarted when the primary fails (log: $(cat "$log"))"

echo "✅ tailscale-secret contract: credential guards skip cleanly, secret apply + restart fallback pinned"
