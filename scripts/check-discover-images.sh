#!/usr/bin/env bash
# Discover-images contract: scripts/discover-images.sh feeds the CI Trivy
# scan (security.yaml). Its load-bearing behaviors are pure text logic over
# rendered manifests + source grep, so they pin with a stubbed `helm` on
# PATH — no cluster, credentials or network.
# Shared by CI (ci.yaml validate job) and local `just validate-discover-images`.
#
# Asserts:
#   - exactly-one-argument usage guard (0 or 2 args fail)
#   - `image:` / `imageName:` lines from rendered output land in images.json
#   - a chart whose render fails is skipped with a warning, not fatal
#   - velero/ts-operator renders get the s3.tailnetFqdn test --set
#   - rendered-only images (even digest-pinned) stay OUT of pinned.json:
#     pinned.json is the fail-closed blocking set and must contain ONLY
#     digest pins authored in this repo's source (discover-images.sh)
#   - both JSON outputs are sorted, and pinned ⊆ images
set -euo pipefail
cd "$(dirname "$0")/.."

scratch="$(mktemp -d "${TMPDIR:-/tmp}/discover-images-check.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
stubbin="$scratch/bin"
mkdir -p "$stubbin"
helm_log="$scratch/helm.log"
: > "$helm_log"

cat > "$stubbin/helm" <<'EOS'
#!/usr/bin/env bash
printf 'helm %s\n' "$*" >> "${HELM_STUB_LOG:?}"
case "${1:-}" in
  repo|dependency) exit 0 ;;
  template)
    case "${3:-}" in
      apps/homepage/)
        printf '%s\n' \
          'image: stub.example/homepage:v1' \
          '- imageName: "stub.example/homepage-tools:v2"' \
          'image: stub.example/rendered-pin@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
        ;;
      platform/velero/)
        echo "stub render failure for velero" >&2
        exit 1
        ;;
      *) echo "kind: ConfigMap" ;;
    esac
    ;;
esac
exit 0
EOS
chmod +x "$stubbin/helm"
export HELM_STUB_LOG="$helm_log"
export PATH="$stubbin:$PATH"

fail() { echo "❌ discover-images contract: $1" >&2; exit 1; }

# --- Usage guard: exactly one argument ---------------------------------------
if bash scripts/discover-images.sh >"$scratch/noargs.log" 2>&1; then
  fail "zero arguments must fail (usage guard)"
fi
grep -q "usage:" "$scratch/noargs.log" || fail "zero-arg failure must print usage"
if bash scripts/discover-images.sh one two >"$scratch/twoargs.log" 2>&1; then
  fail "two arguments must fail (usage guard)"
fi

# --- Happy path with stubbed helm --------------------------------------------
out_dir="$scratch/out"
if ! bash scripts/discover-images.sh "$out_dir" >"$scratch/run.log" 2>&1; then
  cat "$scratch/run.log" >&2
  fail "stubbed run must succeed (source grep alone yields pinned images)"
fi

grep -q "could not render platform/velero/ — skipping" "$scratch/run.log" \
  || fail "unrenderable velero must be skipped with a warning, not abort the run"
grep -q "helm template velero platform/velero/ --set s3.tailnetFqdn=s3-validate.invalid" "$helm_log" \
  || fail "velero render must pass --set s3.tailnetFqdn=s3-validate.invalid (without it the real render fails and velero images silently leave the scan feed)"
grep -q "helm template ts-operator platform/ts-operator/ --set s3.tailnetFqdn=s3-validate.invalid" "$helm_log" \
  || fail "ts-operator render must pass --set s3.tailnetFqdn=s3-validate.invalid"

python3 - "$out_dir" <<'PY'
import json, os, sys

out_dir = sys.argv[1]
def load(name):
    with open(os.path.join(out_dir, name)) as fh:
        return json.load(fh)

errors = []
images, pinned = load("images.json"), load("pinned.json")
for name, lst in (("images.json", images), ("pinned.json", pinned)):
    if lst != sorted(lst):
        errors.append(f"{name} is not sorted")

must_have = {
    "stub.example/homepage:v1",                    # image:
    "stub.example/homepage-tools:v2",              # - imageName:
    "stub.example/rendered-pin@sha256:" + "a" * 64,
}
for img in sorted(must_have):
    if img not in images:
        errors.append(f"rendered image missing from images.json: {img}")
    if img in pinned:
        errors.append(f"rendered-only image must stay advisory (not in pinned.json): {img}")
if not pinned:
    errors.append("pinned.json is empty (fail-closed guard would be vacuous)")
if not all("@sha256:" in p for p in pinned):
    errors.append("pinned.json holds a non-digest-pinned image")
if not set(pinned) <= set(images):
    errors.append("pinned.json is not a subset of images.json")
if errors:
    for e in errors:
        print(f"❌ discover-images contract: {e}", file=sys.stderr)
    sys.exit(1)
PY

echo "✅ discover-images contract: usage guard, rendered extraction, skip-on-failure, fail-closed pinned set"
