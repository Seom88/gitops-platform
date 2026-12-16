#!/usr/bin/env bash
# Per-app contract checks: declarative contracts in tests/contracts/*.yaml
# (schema: tests/contracts/README.md). Shared by CI (ci.yaml validate job,
# default mode) and local `just validate-contracts`.
#
# Default mode (CI-safe, no cluster): validate every contract parses, its
# declared chart/values exist, and its upgrade guard is declared; then
# render each chart from a pristine temp copy (dependency build in mktemp,
# never in the tree — same pattern as check-render-matrix.sh) with values
# schema validation unless the contract opts out.
#
# --runtime mode (local, requires kubectl): structural validation plus,
# for contracts declaring a runtime_probe, a live probe against the
# cluster. Fails while an upgrade is pending and prints the contract's
# database_upgrade.command to run.
set -euo pipefail
cd "$(dirname "$0")/.."
repo_root="$PWD"

usage() {
  echo "usage: $0 [--runtime]"
  echo "  (default)   structural checks + clean helm render per contract (CI-safe)"
  echo "  --runtime   structural checks + live runtime probes (requires kubectl)"
}

mode="structural"
case "${1:-}" in
  "") ;;
  --runtime) mode="runtime" ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 1 ;;
esac

err() {
  if [ -n "${GITHUB_ACTIONS:-}" ]; then
    echo "::error::$1"
  else
    echo "❌ $1" >&2
  fi
}

command -v python3 >/dev/null 2>&1 || { err "check-app-contracts: python3 not found (required to parse tests/contracts/*.yaml)"; exit 1; }

# CONTRACTS_DIR override exists for the negative-schema self-test
# (scripts/check-contract-negatives.sh feeds mutated copies); CI and local
# `just validate-contracts` always use the real tests/contracts/.
contracts_dir="${CONTRACTS_DIR:-tests/contracts}"
if [ -n "${CONTRACTS_DIR:-}" ]; then
  echo "ℹ️  CONTRACTS_DIR override active — validating contracts in: $contracts_dir (not tests/contracts/)"
fi
if ! contract_files="$(find "$contracts_dir" -maxdepth 1 -name '*.yaml' -print 2>/dev/null | sort)"; then
  err "check-app-contracts: cannot read $contracts_dir"
  exit 1
fi
[ -n "$contract_files" ] || { err "check-app-contracts: no contract files found under $contracts_dir (add ${contracts_dir}/<app>.yaml)"; exit 1; }

# Coverage guard: every app chart must be under contract. A new apps/<x>/
# without tests/contracts/<x>.yaml fails here instead of silently riding
# the bare render-matrix pass (which discards output and skips schema).
missing_contracts=""
for chart_yaml in apps/*/Chart.yaml; do
  app_name="$(basename "$(dirname "$chart_yaml")")"
  [ -f "${contracts_dir}/${app_name}.yaml" ] || missing_contracts="${missing_contracts} ${app_name}"
done
if [ -n "$missing_contracts" ]; then
  echo "❌ check-app-contracts: app chart(s) without a contract:${missing_contracts} (add ${contracts_dir}/<app>.yaml)" >&2
  exit 1
fi

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT
records="$tmpdir/records.usv"

# Parse + schema-validate every contract with python3 (same dependency as
# check-yaml.sh). Emits one record per contract, fields joined by the US
# separator (\037 — deliberately NOT tab/space: bash `read` collapses
# consecutive IFS-whitespace delimiters, which would shift empty fields).
# Field order is the contract between this heredoc and the loops below:
#   app chart render_namespace schema_validation values_csv
#   db_required db_namespace db_deployment db_command db_mechanism
#   probe_present probe_namespace probe_deployment probe_command fail_fields_csv
#   contains_csv
if ! python3 - "$contracts_dir" > "$records" <<'PY'
import glob, os, sys
try:
    import yaml
except ImportError:
    print("❌ check-app-contracts: PyYAML not available (pip install pyyaml)", file=sys.stderr)
    sys.exit(1)

TOP = {"app", "chart", "values", "render", "database_upgrade", "runtime_probe"}
RENDER = {"namespace", "schema_validation", "contains", "image_from_values"}
DB = {"required_on_image_bump", "mechanism", "namespace", "deployment", "command"}
PROBE = {"namespace", "deployment", "command", "fail_when_true"}

def bad(f, msg):
    print(f"❌ {f}: {msg}", file=sys.stderr)
    return 1

def token_ok(v):
    return isinstance(v, str) and v != "" and not any(c in v for c in " \t,")

errors = 0
for path in sorted(glob.glob(os.path.join(sys.argv[1], "*.yaml"))):
    stem = os.path.splitext(os.path.basename(path))[0]
    try:
        with open(path) as fh:
            data = yaml.safe_load(fh)
    except Exception as e:
        errors += bad(path, f"YAML parse error: {e}")
        continue
    if not isinstance(data, dict):
        errors += bad(path, "top level must be a mapping")
        continue
    for key in data:
        if key not in TOP:
            errors += bad(path, f"unknown key '{key}' (allowed: {sorted(TOP)}; see tests/contracts/README.md)")
    app = data.get("app")
    if app != stem:
        errors += bad(path, f"app must be '{stem}' (contract file name), got {app!r}")
        app = app if isinstance(app, str) else stem
    chart = data.get("chart")
    if not token_ok(chart):
        errors += bad(path, f"chart must be a non-empty repo-relative path without spaces/commas, got {chart!r}")
        chart = chart if isinstance(chart, str) else ""
    values = data.get("values", [])
    if not isinstance(values, list) or not all(token_ok(v) for v in values):
        errors += bad(path, f"values must be a list of repo-relative paths without spaces/commas, got {values!r}")
        values = [v for v in values if token_ok(v)] if isinstance(values, list) else []
    render = data.get("render") or {}
    if not isinstance(render, dict) or any(k not in RENDER for k in render):
        errors += bad(path, f"render keys allowed: {sorted(RENDER)}")
        render = {}
    rns = render.get("namespace", app)
    if not token_ok(rns):
        errors += bad(path, f"render.namespace must be a non-empty token, got {rns!r}")
        rns = app
    schema = render.get("schema_validation", True)
    if not isinstance(schema, bool):
        errors += bad(path, f"render.schema_validation must be true/false, got {schema!r}")
        schema = True
    contains = render.get("contains", [])
    if not isinstance(contains, list) or not all(
        isinstance(c, str) and c != "" and "\x1f" not in c and "," not in c for c in contains
    ):
        errors += bad(path, f"render.contains must be a list of non-empty substrings without commas, got {contains!r}")
        contains = []
    # image_from_values: dotted key into the contract's values files
    # (first file resolving it to a string wins); the resolved string is
    # prepended to contains. Use for image refs: Renovate bumps
    # tag+digest in values, so a literal pin would fail every bump.
    img_src = render.get("image_from_values", "")
    if img_src != "":
        if not token_ok(img_src) or not all(token_ok(p) for p in img_src.split(".")):
            errors += bad(path, f"render.image_from_values must be a dotted values key (e.g. 'image'), got {img_src!r}")
            img_src = ""
    if img_src:
        errs_before = errors
        resolved = None
        for vf in values:
            try:
                with open(vf) as fh:
                    vdata = yaml.safe_load(fh)
            except Exception as e:
                errors += bad(path, f"render.image_from_values: cannot read values file {vf!r}: {e}")
                break
            cur = vdata
            for part in img_src.split("."):
                cur = cur.get(part) if isinstance(cur, dict) else None
                if cur is None:
                    break
            if isinstance(cur, str) and cur != "":
                resolved = cur
                break
        if resolved is None:
            if errors == errs_before:
                errors += bad(path, f"render.image_from_values key {img_src!r} not found as a string in any values file {values!r}")
        elif "," in resolved or "\x1f" in resolved:
            errors += bad(path, f"render.image_from_values resolved to a value unusable as a contains needle: {resolved!r}")
        elif resolved not in contains:
            contains.insert(0, resolved)
    db = data.get("database_upgrade") or {}
    if not isinstance(db, dict) or any(k not in DB for k in db):
        errors += bad(path, f"database_upgrade keys allowed: {sorted(DB)}")
        db = {}
    db_req = db.get("required_on_image_bump", False)
    if not isinstance(db_req, bool):
        errors += bad(path, f"database_upgrade.required_on_image_bump must be true/false, got {db_req!r}")
        db_req = False
    db_mech = db.get("mechanism", "")
    if db_mech != "" and not token_ok(db_mech):
        errors += bad(path, f"database_upgrade.mechanism must be a non-empty token, got {db_mech!r}")
        db_mech = ""
    db_ns, db_dep, db_cmd = db.get("namespace", ""), db.get("deployment", ""), db.get("command", "")
    for name, val in (("namespace", db_ns), ("deployment", db_dep), ("command", db_cmd)):
        if val != "" and (not isinstance(val, str) or "\x1f" in val):
            errors += bad(path, f"database_upgrade.{name} must be a string, got {val!r}")
            val = ""
        if name == "command":
            db_cmd = val
        elif name == "namespace":
            db_ns = val if isinstance(val, str) else ""
        else:
            db_dep = val if isinstance(val, str) else ""
    probe = data.get("runtime_probe")
    p_present, p_ns, p_dep, p_cmd, p_fields = "false", db_ns, db_dep, "", []
    if probe is not None:
        p_present = "true"
        if not isinstance(probe, dict) or any(k not in PROBE for k in probe):
            errors += bad(path, f"runtime_probe keys allowed: {sorted(PROBE)}")
            probe = {}
        p_ns = probe.get("namespace", db_ns)
        p_dep = probe.get("deployment", db_dep)
        p_cmd = probe.get("command", "")
        p_fields = probe.get("fail_when_true", [])
        if not isinstance(p_cmd, str) or "\x1f" in p_cmd or not p_cmd.strip():
            errors += bad(path, f"runtime_probe.command is required (space-separated argv), got {p_cmd!r}")
            p_cmd = ""
        if not isinstance(p_fields, list) or not p_fields or not all(token_ok(v) for v in p_fields):
            errors += bad(path, f"runtime_probe.fail_when_true must be a non-empty list of field names, got {p_fields!r}")
            p_fields = [v for v in p_fields if token_ok(v)] if isinstance(p_fields, list) else []
        for name, val in (("namespace", p_ns), ("deployment", p_dep)):
            if not token_ok(val):
                errors += bad(path, f"runtime_probe.{name} must be set (directly or via database_upgrade), got {val!r}")
    def b(v):
        return "true" if v else "false"
    print("\x1f".join([app, chart, rns, b(schema), ",".join(values),
                     b(db_req), db_ns, db_dep, db_cmd, db_mech,
                     p_present, p_ns, p_dep, p_cmd, ",".join(p_fields),
                     ",".join(contains)]))
sys.exit(1 if errors else 0)
PY
then
  exit 1
fi

# True when the chart (templates/ + values*.yaml, excluding vendored
# subcharts) declares an automatic upgrade mechanism whose file also runs
# an upgrade/migrate command outside comments: either a Helm
# pre/post-upgrade hook annotation, or an entrypoint hook stage key
# (pre-upgrade/post-upgrade/before-starting) in values — the upstream
# nextcloud chart mounts nextcloud.hooks.<stage> scripts at
# /docker-entrypoint-hooks.d/<stage>/helm.sh.
has_upgrade_mechanism() {
  local chart_dir="$1" f
  [ -d "$chart_dir" ] || return 1
  while IFS= read -r -d '' f; do
    if grep -qE 'helm\.sh/hook:.*(pre|post)-upgrade' "$f" \
       || grep -qE '^[[:space:]]*(pre-upgrade|post-upgrade|before-starting):' "$f"; then
      # No `grep -q` here: exiting at the first match SIGPIPEs the upstream
      # grep, and `set -o pipefail` would read that as "no match" (flaky).
      if grep -vE '^[[:space:]]*(#|[^#]*helm\.sh/hook:|[^#]*(pre-upgrade|post-upgrade|before-starting)[[:space:]]*:)' "$f" | grep -iE '\b(upgrade|migrate)\b' >/dev/null; then
        return 0
      fi
    fi
  done < <(find "$chart_dir/templates" -type f -print0 2>/dev/null; find "$chart_dir" -maxdepth 1 -name 'values*.yaml' -type f -print0)
  return 1
}

split_csv() {
  local csv="$1"
  CSV_PARTS=()
  [ -n "$csv" ] || return 0
  local IFS=','
  read -ra CSV_PARTS <<< "$csv"
}

# --- Phase 1: structural validation (both modes) --------------------------
failed=0
checked=0
while IFS="$(printf '\037')" read -r app chart rns schema values_csv db_req db_ns db_dep db_cmd db_mech p_present p_ns p_dep p_cmd p_fields contains_csv; do
  checked=$((checked + 1))
  if [ ! -f "$repo_root/$chart/Chart.yaml" ]; then
    err "$app: chart path '$chart' has no Chart.yaml (fix 'chart:' in $contracts_dir/$app.yaml)"
    failed=1
    continue
  fi
  split_csv "$values_csv"
  for v in "${CSV_PARTS[@]:-}"; do
    [ -n "$v" ] || continue
    if [ ! -f "$repo_root/$v" ]; then
      err "$app: declared values file '$v' does not exist (fix 'values:' in $contracts_dir/$app.yaml)"
      failed=1
    fi
  done
  if [ "$db_req" = "true" ]; then
    if [ -n "$db_mech" ]; then
      # A declared automatic mechanism must be verifiable in the chart
      # itself; a manually-declared command alone does not satisfy it.
      if [ "$db_mech" = "entrypoint-hook" ] && has_upgrade_mechanism "$repo_root/$chart"; then
        echo "✅ $app: upgrade guard declared (entrypoint-hook upgrade mechanism in chart)"
      elif [ "$db_mech" = "entrypoint-hook" ]; then
        err "$app: database_upgrade.mechanism is 'entrypoint-hook' but no entrypoint/Helm upgrade hook running an upgrade command was found in $chart (templates/ or values*.yaml) — declare the hook in the chart values (see tests/contracts/README.md)"
        failed=1
      else
        err "$app: database_upgrade.mechanism '$db_mech' is not supported (allowed: entrypoint-hook; see tests/contracts/README.md)"
        failed=1
      fi
    elif [ -n "$db_cmd" ] && [ -n "$db_ns" ] && [ -n "$db_dep" ]; then
      echo "✅ $app: upgrade guard declared (runtime command '$db_cmd' in $db_ns/$db_dep)"
    elif has_upgrade_mechanism "$repo_root/$chart"; then
      echo "✅ $app: upgrade guard declared (chart upgrade hook)"
    else
      err "$app: database_upgrade.required_on_image_bump is true but no upgrade path is declared — set database_upgrade.command + namespace + deployment in $contracts_dir/$app.yaml (e.g. command: \"php occ upgrade\"), or add a pre/post-upgrade Helm hook that runs the upgrade in $chart (see tests/contracts/README.md)"
      failed=1
    fi
  else
    echo "✅ $app: contract OK (no database_upgrade guard declared)"
  fi
done < "$records"

[ "$checked" != "0" ] || { err "check-app-contracts: no contracts parsed from $contracts_dir"; exit 1; }
# Structural failures abort before rendering/probing: the contract, not the
# chart, is broken and rendering would only add noise.
test "$failed" = "0" || exit 1

# --- Phase 2a: runtime probes (--runtime) ---------------------------------
if [ "$mode" = "runtime" ]; then
  command -v kubectl >/dev/null 2>&1 || { err "check-app-contracts --runtime: kubectl not found (required for live probes)"; exit 1; }
  probes=0
  while IFS="$(printf '\037')" read -r app chart rns schema values_csv db_req db_ns db_dep db_cmd db_mech p_present p_ns p_dep p_cmd p_fields contains_csv; do
    [ "$p_present" = "true" ] || continue
    probes=$((probes + 1))
    read -ra pargs <<< "$p_cmd"
    if ! out="$(kubectl -n "$p_ns" exec "deployment/$p_dep" -- "${pargs[@]}" 2>&1)"; then
      err "$app: runtime probe failed (kubectl -n $p_ns exec deployment/$p_dep -- $p_cmd): $out"
      failed=1
      continue
    fi
    split_csv "$p_fields"
    for field in "${CSV_PARTS[@]}"; do
      val="$(grep -E "(^|[[:space:]-])${field}:[[:space:]]*" <<< "$out" | head -1 | sed -E 's/^[^:]*:[[:space:]]*//' | tr -d '[:space:]' || true)"
      if [ -z "$val" ]; then
        err "$app: runtime probe output has no '$field:' field (got: $(printf '%s' "$out" | tr '\n' ' '))"
        failed=1
      elif [ "$val" = "true" ]; then
        if [ -n "$db_cmd" ] && [ -n "$db_ns" ] && [ -n "$db_dep" ]; then
          err "$app: upgrade pending ('$field: true') — run: kubectl -n $db_ns exec deployment/$db_dep -- $db_cmd"
        else
          err "$app: upgrade pending ('$field: true') — run the upgrade command declared in $contracts_dir/$app.yaml (database_upgrade.command)"
        fi
        failed=1
      elif [ "$val" != "false" ]; then
        err "$app: runtime probe field '$field' has unexpected value '$val' (expected true/false)"
        failed=1
      fi
    done
    [ "$failed" = "0" ] && echo "✅ $app: runtime probe OK ($p_cmd in $p_ns/$p_dep)"
  done < "$records"
  [ "$probes" != "0" ] || { err "check-app-contracts --runtime: no contracts declare a runtime_probe (nothing to probe)"; exit 1; }
  test "$failed" = "0" || exit 1
  echo "✅ app contracts (runtime): OK ($probes probe(s) clean)"
  exit 0
fi

# --- Phase 2b: clean render (default mode) --------------------------------
command -v helm >/dev/null 2>&1 || { err "check-app-contracts: helm not found (required for clean render; see ci.yaml Setup Helm)"; exit 1; }

if git -C "$repo_root" rev-parse --show-toplevel >/dev/null 2>&1 && [ "$(git -C "$repo_root" rev-parse --show-toplevel)" = "$repo_root" ]; then
  # Same pristine-copy pattern as check-render-matrix.sh (worktree mode):
  # tracked + untracked-but-not-ignored files, so no vendored charts/.
  git -C "$repo_root" ls-files -z -co --exclude-standard | tar --null -T - -cf - | tar -C "$tmpdir" -xf -
else
  # Plain-directory fallback (e.g. a copy under mktemp): copy the tree and
  # prune vendored subchart dirs inside the temp copy only.
  tar --exclude=.git --exclude=.codegraph -cf - -C "$repo_root" . | tar -C "$tmpdir" -xf -
  find "$tmpdir" -mindepth 3 -type d -name charts -prune -exec rm -rf {} +
fi

cd "$tmpdir"
# shellcheck source=./scripts/helm-repos.sh
source "./scripts/helm-repos.sh"
helm_repos_ensure

while IFS="$(printf '\037')" read -r app chart rns schema values_csv db_req db_ns db_dep db_cmd db_mech p_present p_ns p_dep p_cmd p_fields contains_csv; do
  chart_dir="$tmpdir/$chart"
  if grep -q '^dependencies:' "$chart_dir/Chart.yaml" && [ ! -f "$chart_dir/Chart.lock" ]; then
    err "$app: $chart declares dependencies but has no Chart.lock (run helm dependency update and commit it)"
    failed=1
    continue
  fi
  if ! helm dependency build "$chart_dir" >"$tmpdir/$app-dep.log" 2>&1; then
    err "$app: helm dependency build failed for $chart (Chart.lock out of sync?) — $(tail -1 "$tmpdir/$app-dep.log")"
    failed=1
    continue
  fi
  targs=("$app" "$chart_dir" -n "$rns")
  split_csv "$values_csv"
  for v in "${CSV_PARTS[@]:-}"; do
    [ -n "$v" ] && targs+=(-f "$tmpdir/$v")
  done
  [ "$schema" = "true" ] || targs+=(--skip-schema-validation)
  if ! rendered="$(helm template "${targs[@]}" 2>"$tmpdir/$app-render.err")"; then
    err "$app: helm template failed for $chart — $(head -3 "$tmpdir/$app-render.err" | tr '\n' ' ')"
    failed=1
    continue
  fi
  if [ -z "$rendered" ]; then
    err "$app: helm template for $chart rendered empty"
    failed=1
    continue
  fi
  # render.contains: rendered-output substrings the contract pins (image
  # ref, ingress host, service port...). A clean render alone would pass
  # with any of those silently dropped or typo'd.
  split_csv "$contains_csv"
  for needle in "${CSV_PARTS[@]:-}"; do
    [ -n "$needle" ] || continue
    case "$rendered" in
      *"$needle"*) ;;
      *) err "$app: rendered output is missing expected substring: $needle"; failed=1 ;;
    esac
  done
  echo "✅ $app: clean render OK ($chart)"
done < "$records"

test "$failed" = "0" || exit 1
echo "✅ app contracts: OK ($checked contracts render cleanly from a pristine copy)"
