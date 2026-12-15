#!/usr/bin/env bash
# agent-update.sh
# postStartCommand hook: keep omp and opencode at the latest release.
#
# The devcontainer image is rebuilt rarely, so neither agent relies on its
# build-time version: both updaters run on every container start and skip
# silently when already current (omp update applies binary delta patches;
# opencode upgrade re-runs the curl install route for ~/.opencode/bin).
# Failures warn instead of blocking the start.

set -uo pipefail

echo "🔄 Update omp..."
if command -v omp >/dev/null 2>&1 && omp update; then
    omp --version
else
    echo "⚠️  omp update failed — run 'omp update' manually inside the container." >&2
fi

echo "🔄 Update opencode..."
if command -v opencode >/dev/null 2>&1 && opencode upgrade; then
    opencode --version
else
    echo "⚠️  opencode upgrade failed — run 'opencode upgrade' manually inside the container." >&2
fi