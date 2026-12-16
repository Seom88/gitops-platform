# Devcontainer — Isolated AI Agent Environment

A Podman devcontainer for running the omp coding agent against this repository with a deliberately restricted view of the world. Design rationale: [ADR-026](adrs/026-devcontainer-ai-agents.md).

## Security model

| Asset | Access from inside the container |
|---|---|
| Repository files | Read/write (workspace bind) |
| `.env`, repo-root `kubeconfig` | **Masked** with `/dev/null` binds — unreadable |
| SOPS age keys, prod admin `k3s.yaml` | Never mounted |
| Host `~/.ssh` | Only `~/.ssh/id_ed25519` is mounted, read-only — no other key, agent or config |
| Docker/podman socket | Never mounted |
| Tailscale | Not installed — network rides the host client via NAT |
| Cluster (prod) | **Read-only** via dedicated SA `dev-agents`: resources get/list/watch + pod logs, **no Secrets, no ConfigMaps, no exec/attach/portforward, no writes**; token expires (~24h) |
| Cluster (dev) | **Full access** via a staged copy of `DEVCONTAINER_DEV_KUBECONFIG`. This credential can write to the dev cluster; it is never used for prod. |
| `.env` (container environment) | **Selectively forwarded** — the repo `.env` exists on the host and stays masked with `/dev/null` in the workspace (agents cannot read it as a file); `runArgs` passes only the generated `container-env`, which `container-env.sh` fills by allowlist: git identity always, plus `K8S_TS_OAUTH_*`, `S3_ENDPOINT`, `AWS_*`, `SOPS_AGE_KEY_FILE`, `OPENROUTER_API_KEY`, `LLAMA_CPP_BASE_URL` when set (the host lacks the toolchain, so bootstrap/`just` recipes run in-container and need them). `DEVCONTAINER_*` host-staging variables are **never** forwarded. Forwarded values are readable by container processes (`printenv`, `/proc/self/environ`) — accepted tradeoff, ADR-026 amendment 2026-12-16 |
| Internet | Yes (pnpm, agents) |

The host prod admin kubeconfig is never mounted directly. `devcontainer.json` runs `.devcontainer/scripts/dev-kubeconfig.sh` as `initializeCommand` on the host before the container is created (and on subsequent starts). The script stages:

- `$HOME/.kube/devcontainer/prod/kubeconfig` — read-only SA `dev-agents` with a bounded token;
- `$HOME/.kube/devcontainer/dev/kubeconfig` — a copy of `DEVCONTAINER_DEV_KUBECONFIG`, full access to the dev cluster.

`devcontainer.json` mounts the two staging subdirectories read-only at `/home/vscode/.kubeconfigs/{prod,dev}`, and `KUBECONFIG` lists both files. Missing env vars/files only warn: the container still starts and kubectl ignores the missing entry. The script refuses to use the prod admin kubeconfig as the dev source and refuses paths inside the repo. Because `initializeCommand` runs before creation, the staging subdirectories exist when the mounts are applied.

The staged prod kubeconfig must use the **direct API server**, not the Tailscale operator proxy. The proxy (`*.ts.net`) authenticates with your Tailscale identity (`tailnet-admins` → cluster-admin) and ignores the ServiceAccount token, so staging the proxy URL would silently give the agent admin access. If the admin kubeconfig points at a `*.ts.net` proxy, the script resolves the control-plane node, gets its Tailscale IP with `tailscale ip -4`, stages `https://<ip>:6443`, and embeds the cluster CA from `kube-root-ca.crt`. Set `DEVCONTAINER_API_SERVER` to override the URL; `*.ts.net` values are refused.

The dev kubeconfig must contain only dev-cluster credentials (do not point it at a file that also carries prod admin contexts) and should be self-contained (embedded certificate data), because it is copied into the container as-is.

`runArgs` passes a single `--env-file`: the generated `container-env`. `initializeCommand` runs `container-env.sh` on the host, which writes `.devcontainer/local-config/container-env` (gitignored) from the repo `.env` **by allowlist** (maintainer decision, ADR-026 amendment 2026-12-16): `GIT_USER_NAME`/`GIT_USER_EMAIL` always; `K8S_TS_OAUTH_CLIENT_ID`/`K8S_TS_OAUTH_SECRET`, `S3_ENDPOINT`, `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`, `SOPS_AGE_KEY_FILE`, `OPENROUTER_API_KEY` and `LLAMA_CPP_BASE_URL` only when set and non-empty. The host lacks the project toolchain, so `just` recipes (`init-prod`, `secrets-apply`, validate…) run inside the container and need exactly those variables — `bootstrap/init-gitops.sh`, `scripts/tailscale-secret.sh` and `bootstrap/init-sops.sh` are their consumers. Deliberately **not** forwarded: `DEVCONTAINER_PROD_ADMIN_KUBECONFIG`, `DEVCONTAINER_DEV_KUBECONFIG`, `DEVCONTAINER_API_SERVER`, `DEVCONTAINER_TOKEN_DURATION` (host-side `dev-kubeconfig.sh` staging only — above all, the prod admin kubeconfig path never enters the container), and any unknown/custom `.env` key (extend `FORWARDED_KEYS` in `container-env.sh` consciously to expose a new one). The `.env` file itself exists on the host and is masked with `/dev/null` in the workspace mount, so no agent reads it *as a file*; be aware the forwarded values are present in every container process's environment (`printenv`, `/proc/*/environ` inside, `podman inspect` on the host) — that bounded exposure is the accepted tradeoff, which is why the prod credential boundary does **not** rely on forwarded-variable secrecy (read-only `dev-agents` SA kubeconfig, no mounted admin kubeconfig, no SOPS age keys).

SSH exposure is narrow: only `${localEnv:HOME}/.ssh/id_ed25519` is mounted, read-only at `/home/vscode/.ssh/id_ed25519`. A writable `known_hosts`, generated `ssh_config`, and container-specific Git global config live on the `gitops-ssh-known-hosts` volume; `GIT_CONFIG_GLOBAL` points Git at that file for every process, avoiding reliance on a writable home `.gitconfig`. The Git config points `core.sshcommand` at the generated SSH config and stores `GIT_USER_NAME` / `GIT_USER_EMAIL`. Set `GIT_SSH_KEY` to override key selection; the selected key is validated with `ssh-keygen -y`.

## Prerequisites (host)

- `podman` (rootless works — the container runs non-root as `vscode`, uid 1000, with `updateRemoteUserUID: false`)
- The `devcontainer` CLI and `just`
- `kubectl` with a prod admin context, or `DEVCONTAINER_PROD_ADMIN_KUBECONFIG` pointing at the prod admin kubeconfig (outside the repo)
- The prod admin kubeconfig must trust the API server TLS: embedded `certificate-authority-data`, a readable `certificate-authority` file, or a certificate signed by a public CA in the system trust store. `insecure-skip-tls-verify` is refused.
- `tailscale` CLI on the host (optional): used to auto-detect the control-plane Tailscale IP when the admin kubeconfig uses the API server proxy. Otherwise set `DEVCONTAINER_API_SERVER` explicitly.
- Optional dev cluster kubeconfig at `DEVCONTAINER_DEV_KUBECONFIG` (full access)
- `~/.ssh/id_ed25519` present (git over SSH uses only this key)
- RBAC applied in prod: the branch's `platform/ts-operator/templates/users/dev-agents*` files synced by ArgoCD (verify: `kubectl get sa dev-agents -n tailscale`)

Configure the source paths in `.env` (see `.env.example`); the staged copies are created automatically:

```bash
DEVCONTAINER_PROD_ADMIN_KUBECONFIG=$HOME/.kube/prod-admin.yaml
# Optional; auto-detected when the admin kubeconfig uses the Tailscale proxy:
# DEVCONTAINER_API_SERVER=https://<control-plane-tailscale-ip>:6443
DEVCONTAINER_DEV_KUBECONFIG=$HOME/.kube/dev.yaml
```

## First use

No manual kubeconfig step is required: `initializeCommand` prepares both credentials before the container is created.

```bash
just dev-up   # or: devcontainer up --workspace-folder .
```

To prepare/refresh the credentials without starting the container:

```bash
just dev-kubeconfig   # or ./.devcontainer/scripts/dev-kubeconfig.sh
```

If you used the old single-file setup, `$HOME/.kube/devcontainer/kubeconfig` is no longer mounted and can be deleted.

The Wayland socket is resolved by `devcontainer.json` itself from the host environment: `${localEnv:XDG_RUNTIME_DIR}/${localEnv:WAYLAND_DISPLAY}`, defaulting to `/run/user/1000/wayland-0`. Only that single socket crosses into the container — never the whole `XDG_RUNTIME_DIR`, which also holds the host `dbus`, `pipewire`, `gpg-agent` and `ssh-agent` sockets. VS Code's **Dev Containers: Rebuild Container** and `just dev-up` therefore drive exactly the same configuration, with no wrapper.

Because a bind mount cannot be conditional, a host with no Wayland socket at that path (X11 session, TTY, SSH) makes container creation fail instead of starting without clipboard. `just dev-doctor` reports this before you try. Log in to a Wayland session, or export `XDG_RUNTIME_DIR` and `WAYLAND_DISPLAY` in the environment VS Code is launched from, then create the container again.

Everyday recipes:

- `just dev-recreate` — rebuild and recreate after changing `devcontainer.json` or the `Dockerfile` (named volumes survive)
- `just dev-shell` — interactive fish shell as the container user
- `just dev-status` — container state
- `just dev-down` — stop the container, keeping it and its volumes
- `just dev-clean` — remove the container, keeping the volumes
- `just dev-doctor` — check host prerequisites and display-socket detection
- `just dev-build` — build the image without starting the container
- `just dev-kubeconfig` — prepare/refresh both kubeconfigs manually

## Model config (omp)

omp's model config is **not** in the repo. It lives at `/home/vscode/.omp/agent/config.yml` on the `gitops-omp` named volume — drop it in once, or just run `omp` and complete its setup wizard (provider sign-in, `/model`). `post-create.sh` warns if the config is missing. It persists across recreates (`just dev-recreate` keeps the volumes). Provider credentials live on the `gitops-omp` volume (wizard sign-in or API keys in `config.yml` on the same volume). `OPENROUTER_API_KEY` is also forwarded selectively from the repo `.env` (see above), so a key kept there reaches container processes too — but the volume config is the durable home that survives `.env` changes.

## opencode and gentle-ai

opencode (the second coding agent) stores its sessions and provider keys on the
`gitops-opencode` named volume (`~/.local/share/opencode`), and its configuration
(`opencode.json`, agents, skills, commands) on `gitops-opencode-config`
(`~/.config/opencode`). Both survive recreates like every other named volume.

gentle-ai configures opencode at container creation (`post-create.sh`): on a fresh
`~/.gentle-ai` (volume `gitops-gentle`) it runs
`gentle-ai install --agent opencode --preset ecosystem-only --persona custom`; on
an existing state it runs `gentle-ai sync --agent opencode` (idempotent, refreshes
managed assets when the image upgrades). The preset ships engram + skills +
context7 + GGA + default skills; the persona is unmanaged (`custom`) and the
`permissions` guardrails component is opt-in, not in the preset. RDD is ON by
default — change it later via the `gentle-ai` TUI or `gentle-ai review`.
gentle-ai uses the image-pinned engram binary (`GENTLE_AI_ENGRAM_BIN`) instead of
downloading its own, and `GENTLE_AI_NO_SELF_UPDATE=1` keeps the pinned binary.
A failed configuration warns instead of aborting container creation.

omp and opencode are not version-pinned: `postStartCommand` runs
`.devcontainer/scripts/agent-update.sh`, which updates both to the latest release
on every container start (`omp update` applies delta patches, `opencode upgrade`
re-runs the installer). Both skip when already current, and a failure warns
instead of aborting the start — the image is rebuilt rarely, so restarts alone
keep the agents up to date. gentle-ai stays pinned (`v5.3.0`, sha256-verified).

omp is unchanged by gentle-ai: its engram MCP registration (below) stays, and
gentle-ai manages only opencode here.

## Memory (engram)

The engram memory binary is prebuilt at `/home/vscode/.local/bin/engram` (built in a throwaway Dockerfile stage). `post-create.sh` registers it for omp as a **user-scope MCP server** in `~/.omp/agent/mcp.json` (gitops-omp volume) — idempotently, never clobbering an existing entry. The registration uses engram's documented agent-agnostic `engram mcp` stdio route with the `--tools=agent` profile (no omp-specific plugin exists). The memory DB lives at `~/.engram` on the `gitops-engram` volume, so memory persists across recreates. Inside omp the tools appear as `mcp__engram_*`; verify with `/mcp list`.

## Toolchain

The image builds from the `.devcontainer/` context only (`.devcontainer/Dockerfile`, `.dockerignore`), on `mcr.microsoft.com/devcontainers/base:debian13` pinned by digest. It ships:

- git, curl, kubectl, helm, velero, k9s, trivy (versions pinned in `.devcontainer/Dockerfile`; trivy is a static binary whose `image` scan pulls layers from the registry directly, so local CVE triage needs no container engine)
- Node.js via fnm and pnpm (pinned in `.devcontainer/Dockerfile`)
- python3 with uv and a virtualenv at `/opt/venv`
- shellcheck, jq/yq, ripgrep
- fish and starship (gruvbox-rainbow preset)
- omp (oh-my-pi) — coding agent, at `/home/vscode/.local/bin/omp`, latest release, self-updating on every container start via `scripts/agent-update.sh` (postStartCommand)
- opencode — coding agent, at `~/.opencode/bin/opencode` via the official installer (latest release, `--no-modify-path`), on PATH via image ENV + `devcontainer.json` remoteEnv; self-updating on every container start via `scripts/agent-update.sh` (postStartCommand)
- gentle-ai `v5.3.0` — agent config manager, at `/usr/local/bin/gentle-ai` (pinned, sha256-verified tarball)
- engram prebuilt at `/home/vscode/.local/bin/engram`

`just` ships in the image (pinned in the `Dockerfile`), so the repo recipes run inside the container as well. Deliberately absent: the Tailscale client, any container-engine socket, and a host Go toolchain.

## Shell and prompt

`fish` is the `vscode` user's default shell and starship is loaded through `~/.config/fish/conf.d/starship.fish`; no config file needs editing.

The prompt shows a project badge driven by `PROJECT_NAME` (set to `gitops-platform` in `devcontainer.json`) instead of the generic container username, so several devcontainers are easy to tell apart. Change `PROJECT_NAME` per project when copying this setup.

## Refreshing the credential

`initializeCommand` runs the preparation script on every container start, so the prod SA token (`DEVCONTAINER_TOKEN_DURATION`, default 24h) and the dev copy are refreshed automatically. To refresh a running container without restarting, run `just dev-kubeconfig`; the read-only bind mount exposes the new files immediately. Rotate the dev cluster credential the same way you normally rotate it, then rerun the script or restart the container.

## Verifying the agent's view

Inside the container:

```bash
kubectl config get-contexts       # prod-readonly plus the dev context when mounted
kubectl auth can-i --list         # prod: get/list/watch only, no secrets
kubectl get pods -A               # prod read works
kubectl logs -n kube-system <pod> # prod logs work
kubectl get secrets -A            # prod: Forbidden (RBAC)
kubectl delete pod <x>            # prod: Forbidden
```

Both kubeconfigs are mounted read-only, so `kubectl config use-context` cannot persist a switch. Use the dev context explicitly: `kubectl --context <dev-context> ...` or `KUBECONFIG=/home/vscode/.kubeconfigs/dev/kubeconfig kubectl ...`.

## Plugins

`post-create.sh` installs the `opencode-pi` plugin (`omp plugin install npm:opencode-pi`) at user scope (on the `gitops-omp` volume): it bridges OpenCode CLI free models into Pi/omp without an OpenCode login, replacing the retired `pi-freeflow` provider extension (model list + relay proxy, `freeflow/*` model roles). The install is idempotent — skipped when already present — and a failed install warns instead of aborting container creation.


## Agent permissions (omp)

The container's omp enforces its safety policy through the committed **project layer** `.omp/config.yml` at the repo root. Layer order (high → low): runtime flags → `--config` overlay → project `.omp/config.yml` → global `~/.omp/agent/config.yml` → defaults. Inside the container the global config lives on the `gitops-omp` volume and starts from omp's wizard defaults (`approvalMode: yolo`), so the project layer is what actually applies the policy:

- `tools.approvalMode: write` — `read`/`write` run automatically; every `exec` (bash, eval, browser, task…) prompts.
- `tools.restrictedFolders` — `~/.ssh`, `~/.kubeconfigs`, `~/.aws`, `~/.config/gcloud`, `~/.config/Code`: every read, write, edit, search or command rooted there prompts in any mode, and is refused in headless runs and subagents. Paths use `~`, so the same list covers the container home (`/home/vscode`) and a host clone.
- `tools.approval.eval: deny` — the `eval` tool is blocked outright.
- `bash.patterns` — deny `rm -rf /` and piped `curl`/`wget`.
- `toolInterceptor` — judge-gated block when a `read` call targets anything matching `.env`, `secret`, `.pem`, SSH keys, vaults, tfvars, `.kubeconfigs`/`.kube/`.

`tools.restrictedFolders` is replaced wholesale by the project layer, so the list carries every folder to protect (the host global's entries are included via `~`). Boundary: approvals gate omp tool calls, not the OS — `git`/`kubectl` subprocesses still use the mounted SSH key and the staged SA kubeconfigs; what the policy blocks is the agent reading, searching or editing those paths through its own tools. Note: `bash.patterns` match the whole command string as a glob, so a compound like `echo x; rm -rf /` slips past the deny list — the `write` approval tier (every exec prompts) is the backstop for those.

## Troubleshooting

- **`initializeCommand` fails with "must not be inside the staging directory" or "inside the repo tree"**: move `DEVCONTAINER_PROD_ADMIN_KUBECONFIG` outside the repo and the staging directory, update `.env`, then retry. The container is not created until the security check passes.
- **`kubectl` has no context**: check the `initializeCommand` warnings (run `just dev-kubeconfig` to see them again), make sure `DEVCONTAINER_PROD_ADMIN_KUBECONFIG` and/or `DEVCONTAINER_DEV_KUBECONFIG` point at existing files outside the repo, then restart the container. Unset/missing files are skipped by design.
- **`auth whoami` shows your Tailscale user instead of `dev-agents`**: the staged prod kubeconfig is pointing at the Tailscale API server proxy. Set `DEVCONTAINER_API_SERVER` to the direct control-plane Tailscale IP (or install `tailscale` on the host so the script can auto-detect it), rerun `just dev-kubeconfig`, and restart the container.
- **`insecure-skip-tls-verify` or `Certificate authority file not found`**: the prod admin kubeconfig's TLS settings are unusable for staging. Point it at a readable `certificate-authority` file, embed `certificate-authority-data`, or use a publicly trusted certificate; `insecure-skip-tls-verify` is refused on purpose.
- **`error: serviceaccounts "dev-agents" not found`** in the preparation script: the prod ArgoCD ts-operator Application has not synced the new RBAC yet — wait for the sync, or run `just sync`.
- **Token expired errors (401) on prod**: run `just dev-kubeconfig`; the running container picks up the new file through the bind mount.
- **Git over SSH fails**: `~/.ssh/id_ed25519` is absent, so git falls back to the default identity and authentication fails — place the key on the host and restart the container.
- **Container creation fails because the `wayland-0` bind source does not exist**: the host has no Wayland socket at `${XDG_RUNTIME_DIR}/${WAYLAND_DISPLAY}` (X11, TTY or SSH session). The mount is unconditional. Log in to a Wayland session, or export both variables in the environment VS Code inherits, and recreate the container.
- **`.env` missing**: the container still starts — `container-env.sh` always writes the generated file (empty git identity, no forwarded variables) so `--env-file` never fails, and the host-side staging scripts only warn. Inside, git identity is empty and bootstrap/secrets recipes will miss their env vars. Run `just secrets-init` (or copy `.env.example` to `.env`) and fill in the values, then restart the container so `initializeCommand` regenerates `container-env`.
