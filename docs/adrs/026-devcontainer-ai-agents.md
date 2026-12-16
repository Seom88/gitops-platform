# ADR-026: Podman Devcontainer for AI Agents — Least-Privilege SA RBAC

**Status:** Accepted · **Date:** 2026-10-18 · **Deciders:** Seom88 · **Related:** [ADR-010](010-tailscale-oauth-ci-generated.md) (CI OAuth secrets), [ADR-011](011-tailscale-dns-np.md) (operator DNS), [`docs/ci-cd.md`](../ci-cd.md) (kubeconfig paths), [`docs/devcontainer.md`](../devcontainer.md) (usage guide), [`docs/sops.md`](../sops.md) (secret hygiene)

## Context

AI coding agents (opencode + gentle-ai) work inside this repository, and agents attempt to inspect what they should not — in the past an agent reached secret material by decoding SOPS or reading cluster Secrets. The requirement is a development environment that confines agents to the workspace, provides a deliberately read-only view of prod, and allows full access to the separate dev cluster:

- Isolation from the host (podman, no socket mounts, no privileged mode).
- Debian slim base (user decision after evaluating AlmaLinux).
- Agents installed with pnpm, never npm.
- Cluster access with no tailscale package in the container — the host's tailscale client provides the network path.
- Read-only prod cluster RBAC (logs yes, secrets no) authored in `platform/ts-operator/templates/users/`; full access is permitted only to the separate dev cluster.
- No inheritance of the prod admin kubeconfig, `.env`, or SOPS age keys.

## Decision

**A digest-pinned `debian:bookworm-slim` Podman devcontainer (non-root `agent` user) talking to prod's k3s API server directly over the tailnet IP with agent RBAC carried by a dedicated ServiceAccount — never by a Tailscale identity — and to the separate dev cluster using its own kubeconfig.**

- **Minimal image tooling** (no helm/trivy/yamllint/shellcheck/just replication of the `scripts/`+`justfile` toolchain): git, kubectl `v1.37.1`, Node.js 24 LTS from the official tarball, pnpm via the standalone installer (pinned `PNPM_VERSION`), ripgrep, jq.
- **Agents via pnpm:** `opencode-ai` installs through pnpm global (`--allow-build=opencode-ai` is required — pnpm ≥ 10 blocks lifecycle scripts by default and opencode-ai's postinstall selects the native binary). `npm` is not present in the image.
- **Recorded pnpm exception — gentle-ai:** it is absent from the npm/pnpm registries (404 on `gentle-ai` and `@gentleman-programming/gentle-ai`). It installs from the pinned GitHub release tarball `v4.2.0`, sha256-verified against the release's published `checksums.txt`. Like other digest pins, refreshes are manual.
- **Host confinement:** no docker/podman socket mount, no privileged mode, no host networking; the container's access is the writeable workspace bind plus read-only prod/dev staging subdirectories containing the agent kubeconfigs. Prod uses a read-only ServiceAccount token; the separate dev kubeconfig grants full access to dev only.
- **Secret masking:** the workspace bind masks `.env` and a repo-root `kubeconfig` with `/dev/null` binds — agents physically cannot read them even though they live in the mounted tree. SOPS age keys (`~/.config/sops/age/keys.txt`, `/tmp/age-keys.txt`) are never mounted.
- **RBAC shape** (`platform/ts-operator/templates/users/`, plain YAML, applied by the ArgoCD ts-operator Application in both prod and dev): ServiceAccount `dev-agents` (namespace `tailscale`), ClusterRole `dev-agents-read` with explicit get/list/watch rules across core/apps/batch/networking.k8s.io/autoscaling/storage.k8s.io/argoproj.io/cilium.io — pods/log and nodes included — and a hard exclusion of Secrets, ConfigMaps (default decision), and all exec/attach/portforward/write verbs; ClusterRoleBinding `dev-agents-read`.
- **Credential sourcing: ServiceAccount, not Tailscale group.** Group subjects only authorize traffic authenticated through the operator API-server proxy (`beth`); the devcontainer reaches the control-plane's direct Tailscale IP on `:6443` through the host tailscale NAT with plain k8s credentials. The proxy MagicDNS name (`*.ts.net`) must never be staged: it authenticates with the human's Tailscale identity and ignores the ServiceAccount token. Binding a Tailscale group would mean inheriting that identity — which is `cluster-admin` via `tailnet-admins` — recreating exactly the incident class this feature exists to prevent.
- **Kubeconfig provisioning:** `.devcontainer/scripts/dev-kubeconfig.sh` runs as `initializeCommand` on the host before container creation and on subsequent starts (also manually via `just dev-kubeconfig`). It reads the prod admin kubeconfig from `DEVCONTAINER_PROD_ADMIN_KUBECONFIG` (or the current context), extracts the server and TLS settings (embedded CA data, a readable CA file, or system trust; `insecure-skip-tls-verify` is refused). When the admin server is the Tailscale proxy, it resolves the control-plane node, gets its Tailscale IP (`tailscale ip -4`, overridable with `DEVCONTAINER_API_SERVER`), and embeds the cluster CA from `kube-root-ca.crt`. It mints a bounded token (`kubectl create token dev-agents -n tailscale`, `DEVCONTAINER_TOKEN_DURATION`, default 24h), stages it at `$HOME/.kube/devcontainer/prod/kubeconfig` (mode 600), and copies `DEVCONTAINER_DEV_KUBECONFIG` to `$HOME/.kube/devcontainer/dev/kubeconfig`. It never echoes the token, refuses paths inside the repository, and only warns when optional env vars/files are missing.

## Alternatives Considered

| Option | Tradeoff | Verdict |
|---|---|---|
| AlmaLinux base | RHEL-family parity, but the devcontainer Features ecosystem targets Debian/Ubuntu and the surface is larger | Rejected — no RHEL parity requirement; Debian slim is the smallest supported base |
| Reuse the prod human kubeconfig (`tailnet-admins` → cluster-admin) | Zero provisioning work | Rejected — the agent would hold full prod admin: argocd-initial-admin-secret, vault unseal keys, writes |
| Operator API proxy (`tailscale configure kubeconfig beth`) inside the container | Identity-fresh RBAC, no stored token | Rejected — needs per-identity client certs and the human's tailnet groups; the direct-IP path already exists (`docs/ci-cd.md`) |
| Allow Secrets/ConfigMaps in the agent role | Simpler debugging | Deferred — Secrets are the adversarial target; ConfigMaps stay excluded by default, one line to re-add |
| Official `mcr.microsoft.com/devcontainers/base` image | Batteries included | Rejected — heavier than needed for a hand-rolled minimal toolchain |

## Consequences

- The RBAC lands cluster-wide on the next ArgoCD sync of the ts-operator chart — review the `templates/users/` diff before merging.
- The prod SA token is the only prod credential inside the container and expires (24h default): `initializeCommand` refreshes it on every container start, or run `just dev-kubeconfig` to refresh a running container. When configured, the dev kubeconfig is staged as a copy and grants full access to the dev cluster only.
- gentle-ai upgrades are manual (tarball pin, checksum-verified) until it ships to a registry.
- The container still reaches the internet and the tailnet IP; network ACL refinement is a Tailscale-side concern, out of scope here.

## Amendment 2026-10-25

- The runtime image is now `mcr.microsoft.com/devcontainers/base:debian13`, pinned by digest, with the non-root user `vscode` (uid 1000, `updateRemoteUserUID: false`); the hand-rolled Debian slim image is retired.
- The "Reuse the human kubeconfig" alternative stays rejected for prod. The dedicated read-only prod ServiceAccount credential is never replaced with the host `~/.kube/config`.
- helm, k9s, velero, kubectl, just, shellcheck and yamllint are now shipped for operator and lint workflows; the earlier "minimal image tooling" decision no longer holds (trivy remains CI-only, not in the image).
- The prod credential invariant remains: the container receives the read-only ServiceAccount kubeconfig, never the prod admin kubeconfig. `.env` and the repo-root `kubeconfig` are masked with `/dev/null`; no container-engine socket or Tailscale client is mounted.

## Amendment 2026-10-26

- Kubeconfig provisioning moved to `.devcontainer/scripts/dev-kubeconfig.sh` and runs automatically as `initializeCommand` on the host before container creation and on subsequent starts. It stages two independent credentials for two separate clusters under `$HOME/.kube/devcontainer`: prod (read-only SA `dev-agents`, bounded token) and dev (a copy of `DEVCONTAINER_DEV_KUBECONFIG`, full access).
- `devcontainer.json` mounts those staging subdirectories read-only at `/home/vscode/.kubeconfigs/{prod,dev}`; `KUBECONFIG` lists both files. Missing env vars/files only warn, and the script refuses paths inside the repo and refuses to use the prod admin kubeconfig as the dev source.
- The staged prod server is the control-plane's direct Tailscale IP, not the operator proxy (`*.ts.net`): the proxy authenticates with the human's Tailscale identity and ignores the SA token. The script auto-detects the IP with the `tailscale` CLI (override: `DEVCONTAINER_API_SERVER`) and embeds `kube-root-ca.crt` for TLS.
- The prod isolation invariants are unchanged: the admin kubeconfig is never mounted, and full access is deliberately limited to the dev cluster.

## Amendment 2026-12-04

- opencode, pi and gentle-ai are removed from the devcontainer image; omp (oh-my-pi, Stencil Labs) is now the sole coding agent, installed via the official standalone installer (`curl -fsSL https://omp.sh/install | sh -s -- --binary --ref <tag>`) and release-pinned through `ARG OMP_VERSION`, with SHA-256-verified downloads. The installer script itself is not version-pinned — same precedent as the fnm installer.
- omp state and config live in `~/.omp` on the named volume `gitops-omp`, which replaces `gitops-pi` and the four `gitops-opencode-*` volumes (`gitops-gentle-ai` is removed). The model config is user-supplied on the volume (the same pattern as the retired pi/opencode configs); the first run uses omp's setup wizard. Provider credentials live in omp's wizard sign-in or `config.yml` on the `gitops-omp` volume: the repo `.env` is not injected into the container — `initializeCommand` generates `.devcontainer/local-config/container-env` (git identity only), and that is the single `.env`-derived bridge the container receives.
- The "Agents via pnpm" decision no longer holds for coding agents; codegraph remains pnpm-installed. engram is retained as the memory binary; its MCP integration for omp is wired in `post-create.sh` as a user-scope MCP server in `~/.omp/agent/mcp.json` (engram's documented agent-agnostic route — no omp-specific plugin exists).
- The prod credential invariants are unchanged: the container receives the read-only ServiceAccount kubeconfig, never the prod admin kubeconfig; `.env` and the repo-root `kubeconfig` stay masked with `/dev/null`.
- omp's own permission system is enforced in the container through the committed project layer `.omp/config.yml` (layers: runtime flags → `--config` → project → global → defaults): `approvalMode: write`, restricted folders (`~/.ssh`, `~/.kubeconfigs`, cloud dirs), `eval: deny`, deny bash patterns, and a judge-gated interceptor over sensitive reads. The project layer sits above the wizard-default global config on `gitops-omp`, so the container enforces this policy in full; approvals gate omp tool calls, not OS-level subprocess access.

## Amendment 2026-12-15

- opencode and gentle-ai are re-added to the devcontainer image alongside omp; omp stays the primary agent, so this amends the 2026-12-04 removal rather than reversing the stack swap. opencode installs via the official installer (`https://opencode.ai/v2/install`, latest release, `--no-modify-path`, not version-pinned) to `~/.opencode/bin`, on PATH via the image ENV and `remoteEnv`; the installer script itself is not version-pinned — same precedent as fnm/omp.
- omp and opencode are not version-pinned (`ARG OMP_VERSION`/`ARG OPENCODE_VERSION` removed); `.devcontainer/scripts/agent-update.sh` runs as `postStartCommand` and updates both to the latest release on every container start (`omp update` delta patches, `opencode upgrade` re-runs the curl install route), because the image is rebuilt rarely. gentle-ai stays pinned (sha256-verified tarball).
- gentle-ai `v5.3.0` installs from the pinned GitHub release tarball (`gentle-ai_5.3.0_linux_amd64.tar.gz`), sha256-verified against the release's published `checksums.txt` — the registry-absent exception of 2026-10-18 continues. It configures opencode only, from `post-create.sh`: fresh `~/.gentle-ai/state.json` → `gentle-ai install --agent opencode --preset ecosystem-only --persona custom`; existing → `gentle-ai sync`. `GENTLE_AI_ENGRAM_BIN` points at the image-pinned engram binary (no brew/download/go), and omp's engram MCP registration is unchanged.
- The retired `gitops-opencode-*` and `gitops-gentle-ai` volumes (removed 2026-12-04) are superseded by three named volumes: `gitops-opencode` (`~/.local/share/opencode`: sessions, provider keys), `gitops-opencode-config` (`~/.config/opencode`: config + gentle-ai-managed agents/skills), `gitops-gentle` (`~/.gentle-ai`: state/backups).
- Prod credential invariants are unchanged: read-only ServiceAccount kubeconfig only, never the prod admin kubeconfig; `.env` and the repo-root `kubeconfig` stay masked with `/dev/null`.

## Amendment 2026-12-16

- **Selective `.env` forwarding (maintainer decision; supersedes the 2026-12-04 git-identity-only shape and a briefly restored full injection):** a doc-vs-code audit found `runArgs` passing the whole repo `.env` via `--env-file` while the 2026-12-04 amendment and `docs/devcontainer.md` claimed it never crosses into the container, and that the host lacks the project toolchain — so the container shell and `just` recipes (`init-prod`, `secrets-apply`, validate, …) must run inside the devcontainer and need their variables in its environment. Decision: the repo `.env` still exists on the host (and stays masked at `/dev/null` in the workspace, unreadable as a file by agents), but `runArgs` passes **only the generated `container-env`**. `container-env.sh` (host-side `initializeCommand`) fills it by allowlist from `.env`: `GIT_USER_NAME`/`GIT_USER_EMAIL` (always written), plus — only when set — `K8S_TS_OAUTH_CLIENT_ID`/`K8S_TS_OAUTH_SECRET` (init-gitops/tailscale-secret), `S3_ENDPOINT`/`AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`/`SOPS_AGE_KEY_FILE` (init-sops age-key fetch, Velero credentials fallback), `OPENROUTER_API_KEY` (agent provider), and `LLAMA_CPP_BASE_URL` (omp endpoint). Unknown/custom `.env` keys are not forwarded; exposing a new variable inside the container is a conscious `FORWARDED_KEYS` edit in `container-env.sh`.
- **Host-only exclusion, the point of the allowlist:** `DEVCONTAINER_PROD_ADMIN_KUBECONFIG`, `DEVCONTAINER_DEV_KUBECONFIG`, `DEVCONTAINER_API_SERVER` and `DEVCONTAINER_TOKEN_DURATION` are consumed exclusively by `dev-kubeconfig.sh` running as `initializeCommand` on the **host** to stage the bounded kubeconfigs. They are never forwarded — above all the prod admin kubeconfig path must not enter the container.
- **Accepted tradeoff, stated plainly:** forwarded values are part of every container process's environment, so container processes (including agent subprocesses) can read those specific values with `printenv`/`env` or `/proc/self/environ`, and the host user can see them via `podman inspect`. The allowlist bounds *which* values are exposed; it does not make them secret from container processes. This is accepted because the recipes must run in-container; the prod credential invariants are unaffected (read-only `dev-agents` SA kubeconfig staged read-only, prod admin kubeconfig never mounted, no SOPS age keys in the container, `.env` file masked).
