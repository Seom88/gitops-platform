#!/usr/bin/env bash
# container-env.sh
# initializeCommand (host-side): build the ONLY bridge between the repo .env
# and the container environment.
#
# The container must not see the whole .env: it holds provider API keys and the
# path to the prod admin kubeconfig, and --env-file would expose every value to
# every container process (podman inspect on the host, /proc/*/environ inside).
# docs/devcontainer-security-notes.md asks for the opposite: pass only what the
# container genuinely needs — here, the git identity.
#
# Writes .devcontainer/local-config/container-env (gitignored) with only
# GIT_USER_NAME and GIT_USER_EMAIL, taken from .env when present. The file is
# always written (empty values when .env is absent) so runArgs --env-file never
# fails at create time.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT_DIR="${REPO_ROOT}/.devcontainer/local-config"
OUT="${OUT_DIR}/container-env"

mkdir -p "${OUT_DIR}"

strip_quotes() {
    local v="$1"
    v="${v#\"}"; v="${v%\"}"
    v="${v#\'}"; v="${v%\'}"
    printf '%s' "${v}"
}

name=""
email=""
if [ -f "${REPO_ROOT}/.env" ]; then
    name="$(strip_quotes "$(sed -n 's/^GIT_USER_NAME=//p' "${REPO_ROOT}/.env" | tail -n 1)")"
    email="$(strip_quotes "$(sed -n 's/^GIT_USER_EMAIL=//p' "${REPO_ROOT}/.env" | tail -n 1)")"
else
    echo "⚠️  ${REPO_ROOT}/.env absent — container-env will carry an empty git identity." >&2
fi

umask 077
printf 'GIT_USER_NAME=%s\nGIT_USER_EMAIL=%s\n' "${name}" "${email}" > "${OUT}"
echo "✅ container-env written (git identity only) -> ${OUT}"