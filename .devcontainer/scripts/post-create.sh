#!/usr/bin/env bash
# post-create.sh
# Script post creating the devcontainer, to set up permissions and install dependencies.

set -euo pipefail

echo "🔧 Set permissions"

sudo chown -R vscode:vscode \
    /home/vscode/.cache \
    /home/vscode/.local \
    /home/vscode/.local/share \
    /home/vscode/.local/state

# Named volumes mount root-owned, so re-own the dotdirs that live on them.
sudo chown -R vscode:vscode /home/vscode/.engram \
    /home/vscode/.codegraph \
    /home/vscode/.omp

echo "📦 Install omp config..."
# omp config lives in the gitops-omp volume (~/.omp/agent/config.yml) — drop your
# provider/model config there once and it persists across recreates. First run of
# `omp` launches the setup wizard (/login, /model) if no config exists.
mkdir -p ~/.omp/agent
if [ ! -f ~/.omp/agent/config.yml ]; then
    echo "⚠️  ~/.omp/agent/config.yml is missing — omp will run its setup wizard on first launch."
    echo "   Put your omp config there (it lives in the gitops-omp volume), or just run 'omp'."
fi

if [ ! -f .omp/config.yml ]; then
    echo "⚠️  Project .omp/config.yml is missing — the omp permission policy (restricted folders, eval deny, bash patterns, interceptor) will NOT be applied in this workspace."
fi

echo "🧠 Register engram MCP server for omp..."
# WHY MCP stdio, not the gentle-engram plugin: engram ships no omp setup target;
# `engram mcp` (stdio) is its documented agent-agnostic integration, while
# gentle-engram is a pi extension (pi lifecycle API) that omp does not use.
# The memory DB lives at ~/.engram (gitops-engram volume). omp surfaces the
# tools as mcp__engram_* — verify with /mcp list inside omp.
# --tools=agent selects engram's agent-facing tool profile, the same one its
# own OpenCode/Claude Code setups register; the absolute binary path keeps the
# entry independent of PATH.
MCP_JSON="$HOME/.omp/agent/mcp.json"
if [ -f "$MCP_JSON" ] && ! jq -e . "$MCP_JSON" >/dev/null 2>&1; then
    echo "⚠️  $MCP_JSON is not valid JSON — skipping engram registration; fix it manually."
elif jq -e '(.mcpServers // {}) | has("engram")' "$MCP_JSON" >/dev/null 2>&1; then
    echo "   Existing engram entry in $MCP_JSON — leaving it untouched."
else
    # Temp file in the same directory so the mv is atomic (same filesystem).
    tmp="$(mktemp "$MCP_JSON.XXXXXX")"
    if [ -f "$MCP_JSON" ]; then
        jq '.mcpServers = (.mcpServers // {})
            | .mcpServers.engram = {
                command: "/home/vscode/.local/bin/engram",
                args: ["mcp", "--tools=agent"]
              }' "$MCP_JSON" > "$tmp"
    else
        jq -n '{mcpServers: {engram: {
                command: "/home/vscode/.local/bin/engram",
                args: ["mcp", "--tools=agent"]
              }}}' > "$tmp"
    fi
    chmod 644 "$tmp"
    mv "$tmp" "$MCP_JSON"
    echo "   Registered engram in $MCP_JSON (user scope, gitops-omp volume)."
fi

echo "🔌 Install omp plugin pi-freeflow..."
# pi-freeflow is a thin provider extension (model list + relay proxy) that
# supplies the freeflow/* model roles referenced by modelRoles in omp config.
# User scope lands in ~/.omp (gitops-omp volume) -> persists across recreates.
# Idempotent; a failed install warns instead of aborting creation.
if omp plugin list --json 2>/dev/null | jq -e '.npm[]? | select(.name == "pi-freeflow")' >/dev/null 2>&1; then
    echo "   pi-freeflow already installed — skipping."
else
    if omp plugin install pi-freeflow; then
        echo "   pi-freeflow installed (user scope, gitops-omp volume)."
    else
        echo "⚠️  omp plugin install pi-freeflow failed — install it manually inside the container." >&2
    fi
fi

echo "✅ post-creation completed successfully."
