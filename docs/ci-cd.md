# CI / CD

> GitHub Actions, Helm validation, shell linting, and Renovate — how quality is enforced and GitOps stays healthy.

[← Back to README](../README.md) · [Getting Started →](./getting-started.md) · [Architecture →](./features-deep-dive.md)

## Workflows

The workflows are `ci.yaml` (validation) and `security.yaml` (Trivy scans) (`.github/workflows/`) and they are distro-agnostic — no Terraform, no cluster, no credentials, no Tailscale. **CI never touches the cluster.** All deploys happen through GitOps: commit to `main`, ArgoCD pulls, done (see the [deploy model](#deploy-model--argocd-pull-only) below).

> ### Deploy model — GitOps pull-only
>
> The former `deploy.yaml` workflow (CI-connected deploys with a `KUBECONFIG_DATA` Environment secret) was **removed**. Reasons, verified against the repo:
>
> - The root `gitops` Application is self-managing (`root-prod-app.yaml`: `syncPolicy.automated` with `prune` + `selfHeal`, `targetRevision: main`) — every commit to `main` syncs without a push step.
> - The CI-side "gate on green CI" never actually gated ArgoCD: ArgoCD syncs `main` regardless of Actions state. It only sequenced CI's own mutations.
> - The `helm upgrade --install gitops` in CI duplicated what ArgoCD's automated sync already does.
> - Holding the full `k3s.yaml` (commit-level `cluster-admin` client cert) as a GitHub secret gave GitHub total cluster power for one workflow's benefit. Risk > value.
>
> What CI does **not** replace automatically:
>
> - **Secret seeding / rotation** (`just secrets-apply`): SOPS-encrypted secrets and the Tailscale operator OAuth secret are applied from local `.env`, not from GitHub secrets.
> - **First-sync ordering**: a newly added app that needs a seeded secret may sync (and go Pending) before the secret exists — run `just secrets-apply` right after adding it.
>
> | Removed | State |
> |---------|-------|
> | `.github/workflows/deploy.yaml` (gate + deploy jobs) | Deleted — GitOps pull covers deploys |
> | `KUBECONFIG_DATA` Environment secret | Delete it in GitHub (`Environments → prod/dev → secrets`) — admin cert should never live in a CI system |
> | `TS_OAUTH_*` / `K8S_TS_OAUTH_*` / `AWS_*` repo secrets for deploys | No longer consumed by CI — local `.env` is the single credential source (operator OAuth is still consumed by `just secrets-apply`, Velero fallback by `init-gitops.sh`) |
> | `concurrency: deploy-main` / gate logic | Removed with the workflow |
> | `force_reapply` dispatch flag | Replaced by `just init-prod-force` |
>
> GitHub Actions credentials: **none**. The attack surface shrinks accordingly: a compromised Actions environment can no longer reach the API server.

| Workflow | Trigger | Needs cluster | What it does |
|----------|---------|---------------|--------------|
| `ci.yaml` | `push` + `pull_request` + manual | No | Validate job (Helm lint/template, clean-checkout render matrix, platform lint, shellcheck, YAML/JSON sanity) — the CI badge reflects repo validity, not upstream CVEs |
| `security.yaml` | `push` + weekly cron (`0 4 * * 1`) + manual; jobs gated to `main`/`dev` | No | Security jobs (Trivy images + config, SARIF; fail-closed for pinned images) — separate badge so CVE findings never flip CI |

## Deploy model — GitOps pull-only

`git push` is the only deploy act. No workflow installs, syncs, or touches the cluster.

```
commit → push main → CI validates (no cluster) → ArgoCD auto-sync (root gitops app,
automated + prune + selfHeal, targetRevision main) → wave-ordered platform/app sync
```

### Cluster credentials for the operator (you)

Two kubeconfig options, both valid at any time:

| Option | How | Identity |
|--------|-----|----------|
| Direct node (existing) | Local `k3s.yaml` admin kubeconfig → `https://100.64.0.12:6443` | k3s admin client cert — full power |
| Tailscale API server proxy | `tailscale configure kubeconfig beth` (operator MagicDNS name, auth mode — `apiServerProxyConfig.mode` already enabled) | The proxy impersonates **your Tailscale user**; no k8s credential is stored — RBAC applies via `platform/ts-operator/templates/users/clusterrolebinding-tailnet-admins.yaml` (group `tailnet-admins` → `cluster-admin`) |

Naming scheme (googology): nodes follow the aleph-cardinal series (`aleph-*`); the operator/API-gate device is **`beth` (prod)** / **`beth-dev` (dev)** — `platform/ts-operator/values.yaml:hostname`. Renaming changes the operator's MagicDNS name (the old device may linger in the Tailscale admin console — remove it there; ArgoCD/hubble Ingress MagicDNS names are unaffected).

### Break-glass bootstrap & operations (local, admin kubeconfig)

One-time bootstrap and any repair richer than Argo's self-heal need the admin kubeconfig — deliberately **never** a GitHub secret:

1. `just secrets-apply` — SOPS + operator OAuth + Velero fallback from `.env` (single credential source, gitignored).
2. Install ArgoCD itself (prerequisite — ArgoCD bootstrap owns it, not this repo's charts).
3. `just init-prod` → `./bootstrap/init-gitops.sh prod` — ensures credentials, installs the App-of-Apps, Longhorn CSI gate, status checks. Idempotent; rerun to verify status. For dev: `just init-dev` (`values-dev.yaml`, targetRevision `dev` branch).
4. `bootstrap/init-sops.sh` runs inside `just secrets-apply`; on a bare cluster it seeds namespaces + decrypted secrets.

For forks: nothing cluster-side to configure. The only GitHub-side assets remain the repo vars consumed by CI (none cluster-related) and — once Vault returns with the external-secrets recovery system — secret seeding moves in-cluster and the SOPS story ends (see ADR-017, Vault paused not deleted).

### What replaced CI query actions

| Former deploy.yaml behavior | Now |
|-----------------------------|-----|
| `force_reapply` manual dispatch | `just init-prod-force` |
| CI status/diagnostics run | `just init-prod` (idempotent rerun) or `just status-cluster` |
| Auto-apply on secret rotation | `just secrets-apply` (reapplies + rollout-restarts the operator — see `scripts/tailscale-secret.sh`) |
| Tailnet connectivity from runners | Gone — runners never join the tailnet |

### `ci.yaml` — Validate (fast feedback, no cluster)

Triggers: `push` + `pull_request` (all branches) + `workflow_dispatch`. Concurrency per workflow ref (`cancel-in-progress: true`, on the validate job). No cluster, no creds. Split back out from the former merged `CI` workflow so Trivy CVE findings never flip the CI badge — security scans live in `security.yaml` (weekly cron there, since images accumulate CVEs without repo changes).

```yaml
# .github/workflows/ci.yaml — triggers
on:
  push:
  pull_request:
  workflow_dispatch:

permissions:
  contents: read

env:
  HELM_VERSION: # Renovate-pinned — see .github/workflows/

jobs:
  validate:
    runs-on: ubuntu-latest
    timeout-minutes: 10
```

| Step | What it does |
|------|--------------|
| `checkout` | `actions/checkout` `persist-credentials: false` |
| `setup python deps` | Throwaway venv with `pyyaml`, exposed to later steps via `GITHUB_PATH` — ubuntu-latest ships no PyYAML and `check-yaml.sh`/`check-app-contracts.sh` need it |
| `secret scan` | `scripts/check-secrets.sh` — `detect-secrets` (pinned in the script) in a throwaway venv (system Python is externally managed), `detect-secrets-hook --baseline .secrets.baseline` — fail on new secrets, never auto-updates |
| `setup-helm` | `azure/setup-helm`, version from `HELM_VERSION` in the workflow |
| `helm dependency build (gitops)` | `helm dependency build gitops` (no-op if no deps) |
| `helm dependency build (platform charts)` | `helm repo add` for every repo registered in `scripts/helm-repos.sh` + `helm repo update`; loop `platform/*/` → `helm dependency update/build` |
| `lint gitops (prod)` | `helm lint gitops -f gitops/values.yaml` |
| `lint gitops (dev)` | `helm lint gitops -f gitops/values-dev.yaml` |
| `render gitops (prod) — empty check` | `helm template gitops gitops -f gitops/values.yaml > /tmp/gitops-prod.yaml` + `test -s` + `wc -l` + `grep -c '^---'` + `head -n 80` |
| `render gitops (dev) — empty check` | `helm template gitops gitops -f gitops/values-dev.yaml > /tmp/gitops-dev.yaml` + `test -s` |
| `lint platform charts` | Loop `platform/*/` with `Chart.yaml` → `helm lint "$dir"` (fail aggregated via `failed` flag) |
| `clean-checkout render matrix` | `scripts/check-render-matrix.sh ref:HEAD` — archives the committed tree to a temp dir (no gitignored `charts/`; immune to lock mutations from earlier CI steps), runs lock-exact `helm dependency build` (fails on `Chart.yaml`↔`Chart.lock` drift or a missing lockfile) and `helm template` for every `apps/*` + `platform/*` chart, so vendored-dependency-only passes fail here instead of in production. Every render (default + `values-dev`) is also structurally validated: docs carry apiVersion/kind/metadata.name, no unrendered Helm syntax, every container has an image; for `apps/*` charts additionally Service selectors match a pod template and StatefulSet/Ingress service references resolve within the render (platform charts front operator/system pods by design, so cross-references are not same-render invariants there) |
| `kepler policy` | `scripts/check-kepler-policy.sh` — asserts apiserver/kubelet/probe/scrape flows in the rendered kepler policies |
| `policy pairs` | `scripts/check-policy-pairs.sh` — discovers every chart with `ciliumNetworkPolicy.ingress.scrape.enabled` and asserts its scrape ports are covered by monitoring's `clusterPorts` egress |
| `shellcheck` | Install `shellcheck` if missing, then `./scripts/shellcheck-check.sh` — every shell script: `bootstrap/*.sh`, `platform/vault/scripts/bootstrap-vault.sh`, `scripts/*.sh` + `.devcontainer/scripts/*.sh` |
| `yaml sanity` | `python3` + `yaml.safe_load_all` over `**/*.yaml` skipping `/templates/` `/charts/` `platform/longhorn/charts/` and Go templates (`{{`/`{%`); soft-skips locally when PyYAML is not installed (CI installs it in a throwaway venv) |
| `inline image convention` | `scripts/check-inline-images.sh` — fail on split `repository:` + `tag:` blocks in `values*.yaml` (invisible to Renovate Manager 1) |
| `json sanity` | `python3 -m json.tool` over `**/*.json` skipping `charts/.git/node_modules`; warn if `renovate.json` missing |
| `renovate config validation` | `scripts/check-renovate.sh` — `renovate-config-validator renovate.json --no-global` (schema, option names, config migrations) |
| `per-app contracts` | `scripts/check-app-contracts.sh` — every app contract renders cleanly from a pristine copy + upgrade guard present |
| `devcontainer env` | `scripts/check-container-env.sh` — selective `.env` forwarding allowlist contract (ADR-026): exact key set, host-only `DEVCONTAINER_*`/unknown exclusions, missing-`.env` behavior, mode 600 |
| `sops placement` | `scripts/check-sops.sh` — every `*.enc.yaml` matches a `.sops.yaml` creation_rule and lives under `<chart>/sops/` (never `templates/`); single age recipient across rules |
| `validate parity` | `scripts/check-validate-parity.sh` — CI validate scripts == `just validate` aggregate == the sub-recipe list in this doc; every documented `just <recipe>` name exists in the justfile |
| `image discovery` | `scripts/check-discover-images.sh` — stubbed-helm contract for the Trivy feed: usage guard, `image:`/`imageName:` extraction, skip-on-render-failure, fail-closed pinned set (repo-authored digest pins only) |
| `tailscale secret` | `scripts/check-tailscale-secret.sh` — stubbed-kubectl contract: missing/placeholder credentials skip with zero cluster calls; valid credentials apply `operator-oauth` and restart with the primary→fallback deployment logic |
| `init-sops` | `scripts/check-init-sops.sh` — stubbed aws/sops/kubectl contract: env guards fail closed before any call, `templates/` placement aborts before decrypt, velero-first ordering + namespace ensure + age-key cleanup |
| `contract negatives` | `scripts/check-contract-negatives.sh` — mutated contract copies (unknown key, app/stem mismatch, wrong types, comma needles, non-token paths) must be rejected with their messages, anchored by a green baseline via `CONTRACTS_DIR` |
| `dev-kubeconfig guards` | `scripts/check-dev-kubeconfig.sh` — early security guards with `env -i` + scratch HOME (no cluster): refuses outside a git checkout and when the staging dir resolves inside the repo tree |
| `render negatives` | `scripts/check-render-validator-negatives.sh` — mutated fixture renders (missing name/image, unrendered Helm syntax, selector typo, dangling Ingress defaultBackend/StatefulSet refs) must be rejected by `scripts/render-validate.py`; platform exemption + PrometheusRule `{{ }}` carve-out pinned as passes |
| `renovate extraction` | `scripts/check-renovate-extraction.sh` — static ownership contract over `renovate.json`: regex `image:` managers never match `values*.yaml` (helm-values territory; double extraction silently kills branch creation), the CNPG `imageName:` manager is the only sanctioned values exemption, immich chart stays `enabled: false`, and Postgres stays carved out of the automerge group |
| `immich pg guard` | `scripts/check-immich-pg-guard.sh` — CNPG `imageName` Postgres major must match the `vchord` extension image major and custom paths, and the effective Renovate config must block Postgres major updates for `apps/immich/values.yaml`; prints the migration reminder from `docs/immich-postgres-upgrade.md` |
| `yamllint` | `yamllint -c .yamllint.yaml gitops/ platform/ bootstrap/` (preinstalled on the runner; templates ignored, `helm lint` owns them); errors block the job, warnings-only pass — no `continue-on-error` |

Local equivalent: `just validate` (same checks, no creds; render runs before platform so `helm dependency update` lock mutations cannot mask drift). Sub-recipes: `just validate-gitops`, `just validate-render`, `just validate-platform`, `just validate-secrets`, `just validate-scripts`, `just validate-images`, `just validate-yaml`, `just validate-json`, `just validate-renovate`, `just validate-kepler`, `just validate-policy-pairs`, `just validate-contracts`, `just validate-container-env`, `just validate-sops`, `just validate-parity`, `just validate-discover-images`, `just validate-tailscale-secret`, `just validate-init-sops`, `just validate-contract-negatives`, `just validate-dev-kubeconfig`, `just validate-render-negatives`, `just validate-renovate-extraction`, `just validate-immich-pg-guard`.

### `security.yaml` — Security jobs (Trivy scans, no cluster)

Triggers: `push` + weekly cron (`0 4 * * 1`, Mondays 04:00 UTC) + `workflow_dispatch`; jobs are gated to `main`/`dev` refs only (PRs and feature branches skip Trivy). Top-level `permissions: contents: read`. No cluster, no creds.

| Job | What it does |
|-----|--------------|
| `discover` | Renders every chart (`platform/*/` + `apps/*/`, same repo/dependency prep as Validate, `s3.tailnetFqdn=s3-validate.invalid` for Velero) and collects the unique `image:`/`imageName:` refs into a JSON array output (`images`) — no hardcoded list, so Renovate bumps are scanned automatically; a second output (`pinned`) holds the digest-pinned first-party subset that gates fail-closed (matched by repo prefix, so tag/digest bumps keep flowing into the gate). The `image:` matcher also covers `- image:` list-item form (initContainers) and `imageName:` (CNPG Postgres images). The source grep additionally parses one-line inline maps (`image: { repository: X, tag: T })` so charts that cannot render in CI still contribute their values-declared images — those entries may duplicate their rendered counterpart (e.g. `library/nextcloud` alongside `docker.io/library/nextcloud`); Trivy resolves both to the same image |
| `trivy-images` | [`aquasecurity/trivy-action`](https://github.com/aquasecurity/trivy-action) matrix over `fromJson(needs.discover.outputs.images)` with `scanners: vuln`, `severity: HIGH,CRITICAL`, `ignore-unfixed: true`, and a dynamic `exit-code` (`1` only when the exact ref is in `pinned`; `0` otherwise) — per image a single `sarif` scan uploaded via `github/codeql-action/upload-sarif` (`if: always()`, `category: trivy-<sanitized-name>`). Pinned refs use `continue-on-error: false`; advisory refs still report SARIF findings but use `exit 0` and `continue-on-error: true`. One scan per image (SARIF only — a former duplicate `table` scan doubled scan minutes and failure annotations; removed 2026-12-16). The job checks out the repo so Trivy applies `.trivyignore` |
| `trivy-config` | `scan-type: config`, `scan-ref: .` → `trivy-config.sarif` + SARIF upload — complements the PSA restricted policy (v2) |

All jobs run with `permissions: contents: read` + `security-events: write` (least privilege for SARIF upload). Digest-pinned first-party images (homepage, kubectl jobs, velero plugin, aws-cli bucket-init, nextcloud app — digest travels inside the tag) block the workflow on HIGH/CRITICAL findings outside `.trivyignore`; upstream subchart images are advisory (`continue-on-error: true`) because only upstream releases fix them — they stay pinned transitively via `Chart.lock` and are re-scanned weekly. Image names contain `/` and `:`, so the SARIF filename is derived in bash (`safe=${IMAGE//[:\/]/_}`). A chart that fails to render is skipped with a warning instead of breaking discovery; empty discovery fails loudly rather than passing vacuously. Consciously accepted CVEs go in `.trivyignore` (one per line, with justification and review date).

First-party images are digest-pinned (`tag@sha256:…`, tag kept for Renovate). Upstream subchart images are pinned transitively via `Chart.lock`. Renovate's `github-actions` manager already groups these actions for automatic weekly bumps, and the docker regex managers plus `pinDigests` rules track the pinned refs.

Local equivalent: `just scan` (same discovery loop + `HIGH,CRITICAL` table summary; soft-fails if `trivy` is not installed — heavy network pulls, deliberately not part of `just validate`).

### Secret scan (`Secret scan` step in the `validate` job of `ci.yaml`)

`detect-secrets-hook --baseline .secrets.baseline` fails the run on any new potential secret; the baseline is never auto-updated (audit locally with `detect-secrets audit .secrets.baseline`). The install runs in a throwaway venv because the runner's system Python is externally managed (PEP 668). Same hook runs locally via `just validate-secrets` and `pre-commit install` — see [Getting Started](./getting-started.md#pre-commit-fast-local-checks).

## Quality gates

| Gate | How | Where |
|------|-----|-------|
| Helm lint | `helm lint gitops -f gitops/values{,-dev}.yaml` + `helm lint platform/*/` | `ci.yaml`, `just validate-gitops`, `just validate-platform` |
| Helm template | `helm template gitops gitops -f gitops/values{,-dev}.yaml` + empty/manifest count check | `ci.yaml`, `just validate-gitops` |
| Clean-checkout render | `scripts/check-render-matrix.sh` — every `apps/*` + `platform/*` chart rendered from a pristine tree (no vendored `charts/`, lock-exact `dependency build`; CI uses `ref:HEAD`) | `ci.yaml`, `just validate-render` |
| Cilium policy pairs | Scrape ingress ports ⊆ monitoring `clusterPorts`, consumers auto-discovered from values | `ci.yaml`, `just validate-policy-pairs` |
| Kepler policy completeness | apiserver 443/6443, kubelet 10250, probe + scrape ports present in the render | `ci.yaml`, `just validate-kepler` |
| Helm dependencies | `helm dependency build/update gitops` + `platform/*/` (with `helm repo add` for every repo in `scripts/helm-repos.sh`) | `ci.yaml`, `just validate-platform`, `just helm-deps` |
| Shell lint | `scripts/shellcheck-check.sh` — every shell script (`bootstrap/*.sh` incl. `init-sops.sh`, `scripts/*.sh`, `.devcontainer/scripts/*.sh`; soft-skips locally when shellcheck is absent, strict in CI) | `ci.yaml`, `just validate-scripts` |
| YAML syntax | `PyYAML safe_load_all` (Helm templates skipped) + `.yamllint.yaml` | `ci.yaml`, `just validate-yaml` |
| JSON syntax | `python3 -m json.tool` over `**/*.json` | `ci.yaml`, `just validate-json` |
| Inline image convention | No split `repository:` blocks in `values*.yaml` (Renovate-manager-1 invisible) | `ci.yaml` (`validate-images`), `just validate-images`, pre-commit hook |
| Secret scan | `scripts/check-secrets.sh` — `detect-secrets-hook --baseline .secrets.baseline` in a throwaway venv (fail on new) | `ci.yaml`, `just validate-secrets`, `.pre-commit-config.yaml` |
| Image scan | `trivy-action`, `HIGH,CRITICAL` + SARIF (fail-closed for pinned images, advisory for upstream) | `security.yaml`, `just scan`, `.trivyignore` |
| Config scan | `scan-type: config`, misconfig SARIF | `security.yaml`, `just scan-config` |
| Renovate config validation | `renovate-config-validator renovate.json --no-global` — schema, option names, config migrations | `ci.yaml`, `just validate-renovate` |
| App contracts | Every app contract renders cleanly from a pristine copy + upgrade guard present | `ci.yaml`, `just validate-contracts` |
| Full local CI | `just validate` (gitops + render + platform + secrets + scripts + images + yaml + json + renovate + kepler-policy + policy-pairs + contracts + container-env + sops + parity + discover-images + tailscale-secret + init-sops + contract-negatives + dev-kubeconfig + render-negatives + renovate-extraction) | `justfile` |
| Hardened inputs | `helm lint` strict, `null` guards in bootstrap, CSI wait gate before Vault | [Getting Started](./getting-started.md), `bootstrap/init-gitops.sh` |

## Justfile

`just` is the local task runner — all CI checks have a local mirror.

| Recipe | What it does |
|--------|--------------|
| `init-prod` | `./bootstrap/init-gitops.sh prod` — full bootstrap (idempotent, status verifier if App-of-Apps exists) |
| `init-prod-force` | `./bootstrap/init-gitops.sh prod --force` — reapply App-of-Apps even if it exists |
| `init-dev` | `./bootstrap/init-gitops.sh dev` — same with `gitops/values-dev.yaml` |
| `init-dev-force` | `./bootstrap/init-gitops.sh dev --force` |
| `vault-init` | `./platform/vault/scripts/bootstrap-vault.sh` — init + unseal only (per-service config via PostSync Jobs) |
| `pf-argocd` | `kubectl port-forward svc/argocd-server -n argocd 8080:80` |
| `pf-vault` | `kubectl port-forward svc/vault -n vault 8200:8200` |
| `pf-prometheus` | `kubectl port-forward svc/prometheus-kube-prometheus-prometheus -n monitoring 9090:9090` |
| `pf-grafana` | `kubectl port-forward svc/prometheus-grafana -n monitoring 3000:80` |
| `argocd-password` | `kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' \| base64 -d` |
| `vault-token` | Derive `vault-unseal-keys` secret name from pod label `app.kubernetes.io/instance` + `kubectl get secret ... -o jsonpath='{.data.root-token}' \| base64 -d` |
| `status-cluster` | `kubectl get nodes -o wide` + `kubectl get pods -n argocd/vault/monitoring` |
| `validate` | Runs all local validations (`validate-gitops` + `validate-render` + `validate-platform` + `validate-secrets` + `validate-scripts` + `validate-images` + `validate-yaml` + `validate-json` + `validate-renovate` + `validate-kepler` + `validate-policy-pairs` + `validate-contracts`) — mirrors `ci.yaml` validate job; render before platform so lock mutations cannot mask drift |
| `validate-gitops` | `helm dependency build` + `helm lint` prod/dev + `helm template` prod/dev empty check |
| `validate-platform` | `helm repo add` (every repo in `scripts/helm-repos.sh`) + `helm dependency update/build` + `helm lint` per `platform/*/` |
| `validate-render` | Render every `apps/*` + `platform/*` chart from a pristine temp tree (no gitignored `charts/`); catches clean-checkout-only failures |
| `validate-kepler` | Assert kepler apiserver/kubelet/probe/scrape flows in the rendered policies |
| `validate-policy-pairs` | Auto-discover scrape consumers and assert their ports ⊆ monitoring `clusterPorts` |
| `validate-scripts` | `shellcheck` over every shell script — `bootstrap/*.sh` (incl. `init-sops.sh`), `scripts/*.sh`, `.devcontainer/scripts/*.sh` (soft-skips if shellcheck is missing locally; strict in CI via `SCRIPTS_STRICT=1`) |
| `validate-secrets` | `scripts/check-secrets.sh` — detect-secrets in a throwaway venv, baseline-gated |
| `validate-renovate` | `scripts/check-renovate.sh` — `renovate-config-validator renovate.json --no-global` |
| `validate-immich-pg-guard` | `scripts/check-immich-pg-guard.sh` — CNPG Postgres major == vchord extension major + effective Renovate major block for Immich; migration reminder in `docs/immich-postgres-upgrade.md` |
| `validate-contracts` | `scripts/check-app-contracts.sh` — clean render + upgrade guard per app contract |
| `validate-images` | Fail on split `repository:` + `tag:` blocks in `values*.yaml` (invisible to Renovate Manager 1 — use inline `image:`) — mirrors CI, same pre-commit hook |
| `validate-yaml` | `PyYAML` sanity + `yamllint -c .yamllint.yaml gitops/ platform/ bootstrap/` |
| `validate-json` | `python3 -m json.tool` over `**/*.json` |
| `scan` | Discover images from charts + `trivy image --severity HIGH,CRITICAL` per image (soft-fail if missing; not part of `validate`) |
| `scan-config` | `trivy config` misconfig scan of the repo (soft-fail if missing; not part of `validate`) |
| `sync` | `kubectl apply -n argocd -f gitops/` — force ArgoCD sync (App-of-Apps) |
| `diff` | `helm diff upgrade --install gitops gitops/ -n argocd -f gitops/values.yaml` or `helm template` fallback |
| `docs` | `ls -1 docs/*.md docs/**/*.md` |
| `check` | Verify `kubectl`/`helm`/`git`/`jq` are installed |
| `helm-dry-run` | `helm template` per `platform/*/` + `head -3` |
| `helm-deps` | `helm dependency update` per `platform/*/` + `gitops/` |

## Renovate

`renovate.json` runs **Mon/Wed/Fri before 05:00 `Europe/Madrid`**, `config:recommended`, `baseBranchPatterns: ["main"]`, labels `dependencies`, ignores `**/charts/*.tgz`. `vulnerabilityAlerts` is enabled (labelled `security`): CVE fixes get out-of-schedule PRs instead of waiting for the next run — this requires Dependabot alerts enabled in the repo's Security settings. **This repo has no `dev` environment** (single k3s cluster; the `dev` branch is dormant), so Renovate targets `main` directly and ArgoCD pull-deploys `main` on merge — the only gates are CI, `minimumReleaseAge`, and the human review of majors.

| Rule | Update types | Automerge |
|------|--------------|-----------|
| minor/patch — **all datasources** (docker images, helm charts, GitHub Actions, regex managers) | minor, patch | `true` after 3 days (single grouped PR: `all non-major updates`) |
| docker digest bumps on already-pinned refs (`tag@sha256:…` → new bits) | digest | `true` (`minimumReleaseAge: null`, since `timestamp-required` would stall them) |
| Majors — everything | major | `false` (manual review, review the PR before merging) |
| Postgres (`ghcr.io/cloudnative-pg/postgresql`) | any | `false` (every bump restarts the DB pods) — **own manual group**, carved out of `all non-major updates`: a non-automerge dep inside the group freezes automerge for the whole group (this froze digest CVE fixes behind a human-merged group PR until 2026-12-16) |
| Helm charts | minor/patch/major | automerge inherits the minor/patch rule as part of the single `all non-major updates` group — there are no per-chart automerge exclusions (vault/longhorn/cert-manager included); majors still never automerge |
| GitHub Actions | minor/patch/major | automerge inherits the minor/patch rule as part of the same single non-major group |

Effects to be aware of: an automerged minor/patch helm chart deploys to prod via ArgoCD at merge time — `minimumReleaseAge: 3 days` is the only incubation. Digest bumps can merge without waiting (digest ≠ minor/patch, and no reliable `releaseTimestamp` exists). If a helm release burns you, pin the offender with one `packageRules` entry (`matchPackageNames` + `automerge: false`) or revert the commit.

Regex managers cover hardcoded `image:` lines in **templates only** (`platform/*/templates`, `apps/*/templates`, Velero initContainers), CNPG `imageName:` Postgres images, and `HELM_VERSION` in workflows — so digest-pinned refs (`tag@sha256:…`) keep tag bumps flowing with refreshed digests. Everything in `values*.yaml` belongs to the built-in `helm-values` manager (inline maps in nextcloud/immich values, and the plain-string images in homepage/valkey/velero values): a regex manager extracting the same line double-extracts the dep and breaks branch creation (seen as `Error updating branch: update failure` on the `library/nextcloud` digest branch, and homepage updates detected-but-never-proposed until the values patterns were dropped from Manager 1 on 2026-12-16). The **immich chart** dependency (`helmv3`) is disabled (`enabled: false`, maintainer decision) — the immich app images in values still update via `helm-values`. `digest`/`pinDigest` updates run with `minimumReleaseAge: null` (Docker Hub rate-limited `/tags` listings leave no `releaseTimestamp`, which would hold them forever under `timestamp-required`). Postgres image bumps are never auto-merged — every `imageName` change restarts the DB pods. For **Immich** specifically, Postgres **major** updates are disabled because its `vchord` extension image is PG18-only (`matchPackageNames: ghcr.io/cloudnative-pg/postgresql`, `matchFileNames: apps/immich/values.yaml`, `matchUpdateTypes: major`, `enabled: false`); PG18 minor/patch updates remain enabled. `scripts/check-immich-pg-guard.sh` fails if the CNPG image and `vchord` image majors diverge, the path overrides disagree, or the Renovate block disappears; the migration reminder and PG19 checklist live in [Immich PostgreSQL major upgrade](./immich-postgres-upgrade.md). Validate Vault/Longhorn/cert-manager upgrades via `just validate` + `helm template` when in doubt.

## Velero bootstrap

Velero lives outside Vault/ESO (chicken-egg: it backs up Vault). Credentials come primarily from SOPS (`platform/velero/sops/cloud-credentials.enc.yaml`, dedicated keys — see [Velero](./cluster-recovery.md) and [RustFS IAM](./rustfs-iam.md)), applied by `bootstrap/init-sops.sh`. `bootstrap/init-gitops.sh:ensureVeleroCredentials()` only creates an ephemeral `Secret velero/cloud-credentials` from `AWS_*` when the Secret is missing (`.env` / shell env — the same S3 creds used for the SOPS age-key fetch). The chart consumes it via `credentials.existingSecret: cloud-credentials` and a `Job velero-bucket-init` creates the `velero-homelab` bucket idempotently: ArgoCD `Sync` hook (see `platform/velero/templates/job-bucket-init.yaml`), so it runs ahead of the chart's own resources and never blocks itself.

Details, bucket creation, verification, and troubleshooting: **[Velero →](./cluster-recovery.md)**.

---

Next: [Getting Started →](./getting-started.md) · [Features →](./features-deep-dive.md) · [ADRs →](./adrs/) · [Velero →](./cluster-recovery.md)
