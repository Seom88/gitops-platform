# Changelog

All notable changes to this project will be documented in this file.

Format based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

This project has never been released. There is no version tag and no published baseline, so there are no "changes" between releases to record — only the current state. Everything below lives under **[Unreleased]** until the first tag is cut. Churn that never reached a user (refactors and bugfixes to code that was never published) is deliberately absent: that is `git log`'s job, not the changelog's.

### Planned (Roadmap)

- **Formal Velero restore drill** — the manual restore path already works (immich pilot, Oct 2026). What remains is a clean-cluster drill with captured RTO/RPO evidence, deferred to v2.0 by decision. Nothing blocks `v1.0.0`. See [What blocks v1.0.0](./docs/roadmap.md#what-blocks-v100).
- **Vault return (ADR-017)** — re-enable from the frozen archive when dynamic secrets, auto-rotation, or audit become requirements.
- **Phase 5 — Python automation & image security**: ops CLI (Typer), infrastructure tests (pytest/testinfra), Prometheus exporter, maintenance automation
- **v2.0 — Gateway API BYOD**: consolidate per-app Tailscale Ingresses onto a single `gateway-envoy` device.

## [Unreleased]

### Fixed

- **Rancher unreachable through the Tailscale ingress (503/timeout)** — `ts-operator-proxy-egress` in `platform/ts-operator` is the managed-proxy → backend allowlist and had no entry for the Rancher pod. The app side (`rancher-allow-ingress` → TCP 80 from `tailscale.com/managed=true` proxies, external TLS at the Tailscale edge, plain-HTTP pod on :80) was correct, so the tailnet hostname failed while every Rancher-side policy read clean. Added `cattle-system → TCP 80` to the proxy egress. In line with ADR-023's failure mode: check the proxy egress before the app policies. See [ADR-027](./docs/adrs/027-rancher-local-management-plane.md).

### Changed

- **Renovate now targets `main` directly (no `dev` environment exists)** — `baseBranchPatterns` moved from `dev` to `main`; minor/patch (docker images, helm charts, GitHub Actions, regex managers) and docker digest bumps on already-pinned refs automerge to `main` after CI green + `minimumReleaseAge` (3 days; null for digests). Majors keep PRs and never automerge. New `digest → automerge` rule added; the `dev` branch is dormant, not deleted (`gitops/values-dev.yaml`, `just init-dev` kept for a future dev cluster). `docs/ci-cd.md` Renovate table rewritten to match the file (stale `manual-review/*` entries removed) and [ADR-028](./docs/adrs/028-renovate-targets-main.md) added. GitHub-side: enable **Allow auto-merge** + required check `validate` on `main`, drop required approvals (Renovate cannot self-approve) — see ADR-028 §4.
- **CI split into `ci.yaml` + `security.yaml`** — Trivy image/misconfig scans moved out of the merged `CI` workflow into a dedicated `Security` workflow (push to `main`/`dev`, weekly CVE cron, manual dispatch; PRs and feature branches skip Trivy as before). The CI badge now reflects repo validity (lint/render/secret-scan/sanity), not upstream image CVEs; a separate Security badge tracks the Trivy gate (fail-closed for digest-pinned first-party images, advisory otherwise). Weekly CVE cron moved with it; validate no longer runs on schedule.
- **Devcontainer AI agent stack swapped to omp** — opencode, pi and gentle-ai removed from the devcontainer image; omp (oh-my-pi) installed via the official standalone installer, release-pinned (`ARG OMP_VERSION`, SHA-256-verified downloads); engram retained as the memory binary and registered for omp as an MCP server (`~/.omp/agent/mcp.json`, written by post-create.sh). Model config lives on the `gitops-omp` named volume (`~/.omp/agent/config.yml`); first run uses omp's setup wizard. See the [ADR-026](./docs/adrs/026-devcontainer-ai-agents.md) amendment (2026-12-04) and `docs/devcontainer.md`.
- **The devcontainer no longer injects the repo `.env`** — `runArgs --env-file` passed the whole file (provider API keys, `DEVCONTAINER_PROD_ADMIN_KUBECONFIG`) into every container process's environment, readable via `podman inspect` and `/proc/*/environ`. `initializeCommand` now generates `.devcontainer/local-config/container-env` (gitignored) with only the git identity, and that is the single `.env`-derived bridge; a `/dev/null` mask also covers a repo-root `kubeconfig` appearing in the workspace. See the [ADR-026](./docs/adrs/026-devcontainer-ai-agents.md) amendment (2026-12-04) and `docs/devcontainer.md`.
- **omp safety policy for the devcontainer committed as a project layer** — `.omp/config.yml` at the repo root: `approvalMode: write`, restricted folders (`~/.ssh`, `~/.kubeconfigs`, cloud credential dirs), `eval: deny`, deny bash patterns (`rm -rf /`, piped `curl`/`wget`), and a judge-gated interceptor over secret-like read targets. It sits above the global config on the `gitops-omp` volume (wizard defaults = `yolo`), so container agent sessions enforce this policy in full; `post-create.sh` warns when the file is missing.
- **Devcontainer installs the `pi-freeflow` omp plugin at creation** — `post-create.sh` runs `omp plugin install pi-freeflow` at user scope (persisted on the `gitops-omp` volume); the provider extension supplies the `freeflow/*` model roles. Idempotent (skipped when present) and non-fatal on failure.

### Added

**Cluster foundation**

- **App-of-Apps** — ApplicationSets driven by Helm values, platform local/helm split, per-environment values (`values.yaml` / `values-dev.yaml`)
- **GitOps-only architecture** — ArgoCD remains a cluster prerequisite; Longhorn is a first-party wave -1 chart in this repo, and every deploy is ArgoCD pull
- **Longhorn** — distributed block storage (plus local-path for dev environments)
- **RustFS (external)** — S3-compatible object storage (LAN/Tailscale), all in one external endpoint; Loki backed by RustFS S3 (the bucket-init Job creates the `loki` bucket itself, so the `loki-backup` key carries object-level verbs plus `s3:CreateBucket` on `arn:aws:s3:::loki`; see `docs/rustfs-iam.md`)
- **Monitoring stack** — kube-prometheus-stack (Prometheus + Grafana), Loki, and Alloy as a stateless `DaemonSet` log collector
- **Kepler energy exporter** — `platform/kepler` (wave 3, `sync-only`, vendored `0.12.0` from the quay.io OCI repository): per-node/per-pod watts via RAPL with pod attribution, scraped by kube-prometheus-stack (30s, `release: monitoring` label) and Cilium-locked to DNS + kube-apiserver + kubelet egress with a monitoring-only scrape and explicit host probes. First instrument for the solar-energy programme (200W panel / 768Wh battery / ~8-10W average deficit). Kube mode is enabled at runtime by daemonset args (`--kube.enable --kube.node-name=$(NODE_NAME)` via the downward API) because v0.12.0 validates the rendered config before merging CLI flags; `monitor.interval: 30s` and `metricsLevel: [node, container, pod]` are pinned, and resources are sized from measured collection cost (requests `200m/128Mi`, limits `1 core/256Mi`: CPU avg 0.18-0.32 cores, 1m peak 0.51, memory steady ~86MiB — collection completes in 8-10s against the 10s scrape deadline). Measurement-only — host-level power work lives in the provisioning repo. See [ADR-025](./docs/adrs/025-solar-energy-aware-operations.md).
- **Kepler Power Monitor Dashboard** — the official kepler-operator "Power Monitor Dashboard" vendored into `platform/monitoring/dashboards/kepler-power-monitor.json`, with template defaults patched for this deployment (`job=kepler`, `node` includeAll) and its ConfigMap following the repo `grafana_dashboard`/`grafana_folder` sidecar convention; the hex dashboard UID audited into `.secrets.baseline` as a `detect-secrets` false positive.
- **Rancher (local management plane)** — `platform/rancher` (wave 4, `sync-only`, namespace `cattle-system`, vendored `rancher` `2.15.3`): browser UI/RBAC/catalog surface for the one k3s node. Single replica, HTTP backend on :80 behind the Tailscale operator (`tls: external`, no chart-owned Ingress/cert-manager Issuer); empty `bootstrapPassword` (retrieve once via `kubectl -n cattle-system get secret bootstrap-secret -o jsonpath='{.data.bootstrapPassword}' | base64 -d`). ArgoCD remains the deploy engine; Rancher manages only the `local` cluster; no downstream clusters, no CRD management by ArgoCD, runtime `cattle-fleet-*` namespaces uncovered by Cilium policy (documented in ADR-027). Gate: `platformApps.enabled`. See [ADR-027](./docs/adrs/027-rancher-local-management-plane.md).
- **cert-manager** — automated TLS certificates
- **Tailscale operator** — secure `.tailnet` ingress for platform services, no public ports
- **Justfile** — task automation: `init-prod`/`init-dev`, port-forwards, `status-cluster`, checks, helm helpers
- **Architecture Decision Records** — decision history with re-entry conditions

**Secrets** — see ADR-017

- **Vault (paused)** — the repository retains the frozen Raft/TLS/Kubernetes-auth design and Deployment-based auto-unseal controller. It is **not active by default**: Vault is single-replica on this single-node cluster, and the ArgoCD Applications are gated on `vault.enabled`.
- **External Secrets Operator** — per-service `ClusterSecretStore`s with sync-wave ordered configuration. **Paused, not removed**; gated on `eso.enabled`.
- **SOPS + age as the default secrets path** — encrypted-in-git via `<chart>/sops/*.enc.yaml`, `bootstrap/init-sops.sh` + `just secrets-apply`. See `docs/sops.md`.

**Networking** — see ADR-014

- **Cilium 1.20.1 eBPF CNI + Gateway API 1.2.3 + CiliumNetworkPolicy + Hubble** — `ipam: kubernetes`, `kubeProxyReplacement: strict`, `socketLB: hostNamespaceOnly`, `gatewayAPI.enabled`, `cgroup.hostRoot`. Per-namespace `CiliumNetworkPolicy` (gated by `ciliumNetworkPolicy.enabled=true`) with `allow-dns` (kube-dns 53 + `toFQDNs`/`rules.dns`), `allow-egress` (kube-apiserver 443/6443, hubble-relay 4244, intra-ns), `allow-ingress` (intra-ns, Tailscale proxy, host/remote-node/kube-apiserver probes). See `docs/networking.md`.
- **Policy coverage: every first-party workload namespace.** Eleven charts render a gated `CiliumNetworkPolicy` (kepler uses the singular filename); `cert-manager` and `cnpg-system` run upstream charts, while `argocd` is a pre-installed prerequisite and `external-secrets` is an upstream chart disabled by default — their policy belongs to the provisioning layer. See [Policy coverage](./docs/roadmap.md#policy-coverage-adr-014).

**CI/CD and supply chain**

- **Unified CI (`ci.yaml`)** — `validate.yaml` + `security.yaml` merged into one `CI` workflow (validate + security jobs). The former `deploy.yaml` was removed entirely: CI never touches the cluster and deployment is pure ArgoCD pull. See `docs/ci-cd.md`.
- **Local CI parity (T1–T3)** — `just validate-images` and `just scan-config` mirror CI locally; pre-commit gains the `inline-image-convention` hook and `detect-secrets` excludes for `Chart.lock` / `*.enc.yaml`. Trivy image scans stay CI-only.
- **Trivy Operator (in-cluster)** — `platform/trivy-operator` (wave 3, `sync-only`): continuous scanning every 6h, results as CRDs + Prometheus metrics; complements CI-time Trivy.
- **detect-secrets** — pre-commit hook + audited `.secrets.baseline` + CI step, fails on new secrets.
- **Renovate** — weekly updates with mandatory manual review for critical components and grouped automerge for the rest.
- **Pre-commit fast gates** — `detect-secrets`, `check-yaml`/`check-json`, `yamllint`, `shellcheck`.

**Developer environment (Oct 2026)**

- **Podman devcontainer for AI agents** — `.devcontainer/` with a digest-pinned Debian 13 base, fish/starship, kubectl/helm/velero/k9s, Node/pnpm, Python/uv and engram; `.env` and the repo-root kubeconfig masked at `/dev/null`, no container socket, only `~/.ssh/id_ed25519` mounted read-only, and a read-only `dev-agents` production ServiceAccount. See [ADR-026](./docs/adrs/026-devcontainer-ai-agents.md) (renumbered from 025 to avoid the solar ADR collision) and `docs/devcontainer.md`.
- **Two staged kubeconfigs** — `dev-kubeconfig.sh` runs on the host before create/start, stages prod (read-only) and dev (full) contexts, resolves the control-plane Tailscale IP directly, embeds the cluster CA, and refuses `insecure-skip-tls-verify` or a `*.ts.net` proxy.
- **CI tooling** — `HELM_VERSION` bumped to v4.3.1; `actions/checkout@v7` and `azure/setup-helm@v5`.

**Storage and applications**

- **Velero** — automated backup (wave 0, S3-compatible RustFS backend, bucket `velero-homelab`, FQDN injected from `gitops/values.yaml`; `daily-full` moved from `02:00` (≈21:00 COT, night reserve) to the solar peak `18:00` server-pod UTC = 13:00 America/Bogota — panel output covers the burst, 30d TTL, all namespaces, Longhorn volumes via FsBackup; subchart `12.2.1` / app `1.18.2`). Vault is excluded by policy — Raft restores from Velero corrupt the cluster. **Backup is running; the manual restore path is verified** (immich pilot, Oct 2026). The formal clean-cluster drill remains v2.0. See [What blocks v1.0.0](./docs/roadmap.md#what-blocks-v100) · [ADR-025](./docs/adrs/025-solar-energy-aware-operations.md).
- **Shared Valkey cache service** — `platform/valkey` (wave 2, `wave-policy: healthy`, namespace `valkey`, PVC 1Gi `longhorn-encrypted`) consumed by immich (redis db 0) and nextcloud (redis db 1); no `requirepass`, isolation via per-namespace Cilium policy generated from a `consumers` list. immich now points at `valkey.valkey.svc.cluster.local` on server + machine-learning, and its bundled `immich-valkey` subchart resources are disabled and pruned. See [ADR-021](./docs/adrs/021-shared-valkey-cache-service.md).
- **Barman** — Postgres WAL archiving + PITR for stateful app databases.
- **Homepage** — digest-pinned dashboard (wave 3), tailnet suffix centralized via `myDomain` for dashboard links only.
- **Immich + CloudNativePG** — `apps/immich` (wave 5) on the cloudnative-pg operator (wave -1); library PVC 100Gi→30Gi, DB PVCs 5Gi→2Gi each; `existingClaim` double-nesting fix for the `immich.immich` wrapper/subchart values.
- **Nextcloud** — `apps/nextcloud` (wave 6, `sync-only`): upstream chart `nextcloud/nextcloud 9.4.1` (appVersion 35.0.2, apache flavor, digest-pinned) over a dedicated `nextcloud-database` CNPG cluster (initdb, PG 18.6, Barman to the shared `cnpg-db-backups` bucket with prefix `nextcloud/`), cache + file locking on the shared Valkey (redis `dbindex: 1`), data PVC 50Gi `longhorn-encrypted`, per-app Ingress `nextcloud.lonk-mirfak.ts.net`, and a Homepage entry. See [ADR-022](./docs/adrs/022-nextcloud-on-kubernetes.md).
- **Collabora Online (CODE) on Nextcloud** — the bundled `collabora` subchart enabled (1 replica, HPA off, `collabora/code:25.04.9.4.1`), exposed at `collabora.lonk-mirfak.ts.net` through its own per-app Ingress; 9980 opened on the app ingress policy and on `ts-operator-proxy-egress`, which is the one that silently breaks it. The ingress template now loops over the `tailscaleIngress` values block instead of hardcoding one object. The Nextcloud-side wiring (`richdocuments`, disabling the conflicting bundled `office` app, and `wopi_url`) is an idempotent `post-install,post-upgrade` helm hook Job — `apps/nextcloud/templates/collabora-occ-job.yaml` — that mounts the same PVC subPaths the app Deployment does, so `occ` reads the real `config.php` with no credentials in git, and gates on coolwsd actually serving a discovery document. See [ADR-023](./docs/adrs/023-collabora-online-code.md).
- **Measured storage rightsizing** — Longhorn `default-disk` reserve 30%→15% (~70Gi freed), encrypted volumes enrolled in daily remote backup; Prometheus 15Gi→12Gi, Loki 5Gi→2Gi (chunks/rules on RustFS `loki` bucket).
- **Tailscale ingress per chart** — `platform/ts-ingress` chart deleted; each chart owns its own Tailscale Ingress (amends ADR-018). All Ingresses now share a 2-replica `ProxyGroup` (`ingress-proxies`) + `ProxyClass` (`prod-proxies`), annotated `tailscale.com/proxy-group: ingress-proxies`; ProxyGroup proxy traffic is allow-listed through the per-app Cilium policies (without that entry, tailnet Proxies run but every app is unreachable).
