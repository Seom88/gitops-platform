#!/usr/bin/env bash
# container-env.sh
# initializeCommand (host-side): build the SELECTIVE bridge between the repo
# .env and the container environment.
#
# Maintainer decision (ADR-026, amendment 2026-12-16): the repo .env itself is
# NOT passed to the container (no `--env-file=${localWorkspaceFolder}/.env` in
# runArgs) and the workspace bind masks the .env FILE at /dev/null, so agents
# cannot read it as a file. Instead, this script copies only the variables the
# in-container shell and `just` recipes genuinely need — the host does not
# carry the project toolchain, so bootstrap/validate/secrets recipes run
# inside the devcontainer:
#
#   K8S_TS_OAUTH_CLIENT_ID / K8S_TS_OAUTH_SECRET — bootstrap/init-gitops.sh,
#     scripts/tailscale-secret.sh (via `just secrets-apply` / `just init-prod`);
#     K8S_TS_OAUTH_CLIENT_SECRET is the documented fallback alias for the
#     secret in init-gitops.sh, forwarded when set
#   S3_ENDPOINT / AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY /
#     SOPS_AGE_KEY_FILE — bootstrap/init-sops.sh (age-key fetch from RustFS)
#     and the Velero credentials fallback in init-gitops.sh / justfile
#   OPENROUTER_API_KEY — provider key for the coding agents
#   LLAMA_CPP_BASE_URL — non-sensitive llama.cpp endpoint omp reads
#   GIT_USER_NAME / GIT_USER_EMAIL — git identity (always written, may be empty)
#
# Deliberately NOT forwarded (host-side only): DEVCONTAINER_PROD_ADMIN_KUBECONFIG,
# DEVCONTAINER_DEV_KUBECONFIG, DEVCONTAINER_API_SERVER and
# DEVCONTAINER_TOKEN_DURATION — consumed exclusively by dev-kubeconfig.sh,
# which runs as initializeCommand on the HOST to stage the bounded kubeconfigs.
# Those values (above all the prod admin kubeconfig path) never enter the
# container. Unknown/custom .env keys are not forwarded either: to expose a
# new variable inside the container, add its name to FORWARDED_KEYS below.
#
# Accepted tradeoff: forwarded values are part of every container process's
# environment, so container processes (including agent subprocesses) can read
# them via printenv / /proc/self/environ. That is the price of running the
# project's bootstrap recipes inside the container; the prod credential
# boundary does not rely on it (read-only dev-agents SA kubeconfig, no mounted
# admin kubeconfig, no SOPS age keys in the container).
#
# Writes .devcontainer/local-config/container-env (gitignored). The file is
# always written (empty git identity and no forwarded keys when .env is
# absent) so runArgs --env-file never fails at create time.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT_DIR="${REPO_ROOT}/.devcontainer/local-config"
OUT="${OUT_DIR}/container-env"
ENV_FILE="${REPO_ROOT}/.env"

# Variables forwarded into the container environment when set (non-empty) in
# .env. Keep this list in sync with ADR-026 (amendment 2026-12-16) and
# docs/devcontainer.md.
FORWARDED_KEYS=(
    K8S_TS_OAUTH_CLIENT_ID
    K8S_TS_OAUTH_SECRET
    K8S_TS_OAUTH_CLIENT_SECRET
    S3_ENDPOINT
    AWS_ACCESS_KEY_ID
    AWS_SECRET_ACCESS_KEY
    SOPS_AGE_KEY_FILE
    OPENROUTER_API_KEY
    LLAMA_CPP_BASE_URL
)

mkdir -p "${OUT_DIR}"

strip_quotes() {
    local v="$1"
    v="${v#\"}"; v="${v%\"}"
    v="${v#\'}"; v="${v%\'}"
    printf '%s' "${v}"
}

# Last occurrence wins, matching how a shell sourcing the file would behave.
extract_key() {
    local key="$1"
    local raw
    raw="$(sed -n "s/^${key}=//p" "${ENV_FILE}" | tail -n 1)"
    # CRLF-edited .env: drop the trailing CR BEFORE unquoting, otherwise a
    # quoted value keeps its closing quote (CR sat after it) and the CR
    # itself leaks into the forwarded value.
    raw="${raw%$'\r'}"
    strip_quotes "$raw"
}

name=""
email=""
forwarded=()
if [ -f "${ENV_FILE}" ]; then
    name="$(extract_key GIT_USER_NAME)"
    email="$(extract_key GIT_USER_EMAIL)"
    for key in "${FORWARDED_KEYS[@]}"; do
        value="$(extract_key "${key}")"
        if [ -n "${value}" ]; then
            forwarded+=("${key}=${value}")
        fi
    done
else
    echo "⚠️  ${ENV_FILE} absent — container-env will carry an empty git identity and no forwarded variables." >&2
fi

umask 077
{
    printf 'GIT_USER_NAME=%s\nGIT_USER_EMAIL=%s\n' "${name}" "${email}"
    for line in "${forwarded[@]:-}"; do
        # Guard: empty array with set -u on older bash expands as one empty word.
        [ -n "${line}" ] && printf '%s\n' "${line}"
    done
} > "${OUT}"
# umask only applies at creation; tighten a pre-existing file from earlier runs.
chmod 600 "${OUT}"
echo "✅ container-env written (git identity + ${#forwarded[@]} forwarded variable(s)) -> ${OUT}"
