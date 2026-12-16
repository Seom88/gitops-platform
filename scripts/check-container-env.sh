#!/usr/bin/env bash
# Devcontainer env allowlist contract: .devcontainer/scripts/container-env.sh
# is the sole bridge between the host .env and the container environment
# (ADR-026, amendment 2026-12-16). Shared by CI (ci.yaml validate job) and
# local `just validate-container-env`.
#
# Runs the real script against fake .env files in a mktemp scratch tree
# (never the repo .env, never real secrets) and asserts:
#   - the forwarded key set is exactly the allowlist (git identity always,
#     the named variables only when set and non-empty)
#   - host-only DEVCONTAINER_* variables, unknown keys and decoy lines
#     (prefixed names, key names inside other values) never leak through
#   - duplicate keys resolve last-wins, quoted values are unquoted, empty
#     forwarded values are omitted
#   - missing .env still writes the generated file (git identity only,
#     exit 0) and the output is mode 600, including on rerun over a
#     pre-existing looser-mode file
set -euo pipefail
cd "$(dirname "$0")/.."

src=".devcontainer/scripts/container-env.sh"
[ -f "$src" ] || { echo "❌ missing $src" >&2; exit 1; }

scratch="$(mktemp -d "${TMPDIR:-/tmp}/container-env-check.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/.devcontainer/scripts" "$scratch/.devcontainer/local-config"
cp "$src" "$scratch/.devcontainer/scripts/container-env.sh"
script="$scratch/.devcontainer/scripts/container-env.sh"
out="$scratch/.devcontainer/local-config/container-env"
env_file="$scratch/.env"

fail() { echo "❌ container-env contract: $1" >&2; exit 1; }
run() { bash "$script" >/dev/null; }
# GNU stat on Linux, BSD stat fallback (macOS local runs).
file_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# --- Case 1: full fake .env (every .env.example key + decoys) -----------------
cat > "$env_file" <<'EOF'
K8S_TS_OAUTH_CLIENT_ID=ts-id
K8S_TS_OAUTH_SECRET=ts-secret
K8S_TS_OAUTH_CLIENT_SECRET=ts-alias-secret
S3_ENDPOINT=https://rustfs.example.ts.net
AWS_ACCESS_KEY_ID=first-key-should-lose
AWS_ACCESS_KEY_ID=last-key-wins
AWS_ACCESS_KEY_ID_EXTRA=decoy-extra
AWS_SECRET_ACCESS_KEY=aws-secret
SOPS_AGE_KEY_FILE="/tmp/age.txt"
OPENROUTER_API_KEY=sk-or-fake
GIT_USER_NAME=tester
GIT_USER_EMAIL=t@example.com
DEVCONTAINER_PROD_ADMIN_KUBECONFIG=/secret/prod-admin
DEVCONTAINER_DEV_KUBECONFIG=/secret/dev-kubeconfig
DEVCONTAINER_API_SERVER=https://100.64.9.9:6443
DEVCONTAINER_TOKEN_DURATION=99h
LLAMA_CPP_BASE_URL=http://host.containers.internal:8080/v1
CUSTOM_UNKNOWN_KEY=custom-must-not-forward
NOTE=mentions AWS_SECRET_ACCESS_KEY=decoy-substring
EOF
run

expected_keys="$(printf '%s\n' \
    AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY GIT_USER_EMAIL GIT_USER_NAME \
    K8S_TS_OAUTH_CLIENT_ID K8S_TS_OAUTH_CLIENT_SECRET K8S_TS_OAUTH_SECRET \
    LLAMA_CPP_BASE_URL OPENROUTER_API_KEY S3_ENDPOINT SOPS_AGE_KEY_FILE | sort)"
actual_keys="$(cut -d= -f1 "$out" | sort)"
[ "$actual_keys" = "$expected_keys" ] \
    || fail "forwarded key set differs from allowlist"$'\n'"expected: $expected_keys"$'\n'"actual:   $actual_keys"

for line in \
    "GIT_USER_NAME=tester" \
    "GIT_USER_EMAIL=t@example.com" \
    "K8S_TS_OAUTH_CLIENT_ID=ts-id" \
    "K8S_TS_OAUTH_SECRET=ts-secret" \
    "K8S_TS_OAUTH_CLIENT_SECRET=ts-alias-secret" \
    "S3_ENDPOINT=https://rustfs.example.ts.net" \
    "AWS_ACCESS_KEY_ID=last-key-wins" \
    "AWS_SECRET_ACCESS_KEY=aws-secret" \
    "SOPS_AGE_KEY_FILE=/tmp/age.txt" \
    "OPENROUTER_API_KEY=sk-or-fake" \
    "LLAMA_CPP_BASE_URL=http://host.containers.internal:8080/v1"; do
    grep -Fxq "$line" "$out" || fail "missing or wrong line: $line"
done

if grep -qE 'DEVCONTAINER_|CUSTOM_UNKNOWN_KEY|decoy|prod-admin|100\.64\.9\.9|99h|first-key-should-lose' "$out"; then
    fail "host-only, unknown or decoy value leaked into container-env"
fi

[ "$(file_mode "$out")" = 600 ] || fail "fresh output mode is not 600"

# Rerun over a pre-existing looser file tightens it back to 600.
chmod 644 "$out"
run
[ "$(file_mode "$out")" = 600 ] || fail "rerun did not tighten pre-existing output to 600"

# --- Case 2: empty forwarded values are omitted, git identity always written -
cat > "$env_file" <<'EOF'
GIT_USER_NAME=tester
GIT_USER_EMAIL=t@example.com
OPENROUTER_API_KEY=
S3_ENDPOINT=""
EOF
run
[ "$(cut -d= -f1 "$out" | sort | tr '\n' ' ')" = "GIT_USER_EMAIL GIT_USER_NAME " ] \
    || fail "empty forwarded values must be omitted (got: $(cut -d= -f1 "$out" | tr '\n' ' '))"

# --- Case 3: missing .env writes git-identity-only file, exit 0 --------------
rm "$env_file"
run
[ "$(wc -l < "$out")" = 2 ] || fail "missing .env must still produce the 2 git identity lines"
grep -Fxq 'GIT_USER_NAME=' "$out" || fail "missing .env must write empty GIT_USER_NAME"
grep -Fxq 'GIT_USER_EMAIL=' "$out" || fail "missing .env must write empty GIT_USER_EMAIL"

# --- Case 4: boundary parsing — CRLF endings, '=' inside values, single quotes -
# A .env edited on Windows must not smuggle a \r into forwarded values, a
# value may legitimately contain '=' (tokens/URLs), and single-quoted
# values unquote like double-quoted ones.
# NOTE: the detect-secrets pragma must not trail a continuation backslash
# (backslash-space-comment is not a line continuation) — assignment line.
aws_line="AWS_SECRET_ACCESS_KEY='single-quoted-secret'"  # pragma: allowlist secret
printf '%s\r\n' \
    'GIT_USER_NAME=crlf-tester' \
    "$aws_line" \
    'S3_ENDPOINT=https://s3.example.ts.net/path?token=a=b=c' \
    > "$env_file"
run
grep -Fxq 'GIT_USER_NAME=crlf-tester' "$out" || fail "CRLF: git name must be forwarded without CR (got: $(cat "$out"))"
grep -Fxq "AWS_SECRET_ACCESS_KEY=single-quoted-secret" "$out" || fail "single-quoted value must be unquoted"
grep -Fxq 'S3_ENDPOINT=https://s3.example.ts.net/path?token=a=b=c' "$out" || fail "value containing '=' must be forwarded intact"
if grep -q $'\r' "$out"; then
    fail "no CR may leak into the generated container-env"
fi

echo "✅ container-env contract: allowlist, exclusions, parsing and permissions all hold"
