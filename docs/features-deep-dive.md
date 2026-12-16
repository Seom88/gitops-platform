# Features Deep Dive

Detailed technical explanations of the key features implemented in this project. Use this alongside the README for comprehensive understanding.

---

## 🔐 Secrets Management — SOPS default, Vault paused

> **Current default: SOPS + age** (Vault paused, not deleted — [ADR-017](./adrs/017-vault-paused-sops-default.md)). New secrets ship encrypted in git (`<chart>/sops/*.enc.yaml`), applied out-of-band by `bootstrap/init-sops.sh` (`just secrets-apply`). Full workflow: [SOPS guide](./sops.md).

### What's Implemented

**SOPS + age (live path):**
- Encrypted-in-git secrets — only `data`/`stringData` encrypted, metadata stays readable
- No Helm templating inside `.enc.yaml` (pure YAML) — conditionals live in wrapper templates
- Age key restored from RustFS (`s3://secrets-homelab/sops/keys.txt`), shredded after apply
- Applied locally via `just secrets-apply` — CI holds no cluster credentials

**Vault (paused — chart frozen in place, 1 replica):**
- Raft storage with TLS for client-server and node-to-node communication — the chart supports a 3-node quorum, but the cluster is single-node (ADR-019), so it runs 1 replica
- Auto-unseal via the `vault-autounseal` Deployment — unseals Vault after a pod restart
- Kubernetes auth method — applications authenticate via service account tokens
- External Secrets Operator (ESO) — syncs secrets from Vault → native K8s Secrets
- Per-service ClusterSecretStores — least-privilege per-application access

### Why This Matters

Vault is the industry standard for secrets management. Designing it from scratch (not just installing it), then **choosing to pause it** while SOPS + age covers the live path, demonstrates:
- Understanding of distributed systems (Raft consensus, quorum tradeoffs)
- TLS/PKI knowledge
- Production-grade security patterns
- Kubernetes RBAC integration
- Judgement: shipping the simpler path when the operational cost is not justified yet ([ADR-017](./adrs/017-vault-paused-sops-default.md))

### How It Works (when Vault is re-enabled)

1. **Initialization** — Bootstrap script generates Vault init keys, unseals cluster, and configures Kubernetes auth
2. **Secret Storage** — Applications store secrets in Vault (e.g., `secret/app/database/password`)
3. **Sync to K8s** — External Secrets Operator watches Vault, syncs to native Secrets
4. **Pod Injection** — Applications read from K8s Secrets or use Vault agent for direct injection
5. **Auto-Unseal** — a `vault-autounseal` Deployment watches the Vault pods and unseals them after a restart

### Key Files

- Configuration: [`platform/vault/Chart.yaml`](../platform/vault/Chart.yaml)
- Templates: [`platform/vault/templates/`](../platform/vault/templates/)
  - StatefulSet (1 replica, upstream `vault` subchart): `values.yaml`
  - Network Policies: `networkpolicy.yaml`
  - ClusterSecretStores: `eso/cluster-store-monitoring.yaml` # pragma: allowlist secret
  - Auto-unseal Deployment: `unseal/deployment-autounseal.yaml`
- Bootstrap: [`bootstrap/init-gitops.sh`](../bootstrap/init-gitops.sh) (Vault init & auth setup)
- ADR: [ADR-002: Vault Config Decentralization](./adrs/002-vault-config-decentralization.md)

---

## 🌐 Zero-Trust Networking with Tailscale

### What's Implemented

**Tailscale Operator** for mesh VPN ingress — one Ingress + device per app:
- One MagicDNS device/hostname per app (`argocd`, `grafana`, `prometheus`, `longhorn`, `homepage`, `hubble`, `immich`, `nextcloud`, `collabora` on `*.lonk-mirfak.ts.net`; `-dev` suffix in dev; `vault` ships no device while gated off, ADR-017), each served at `/` root — no subpath routing — see [ADR-018](./adrs/018-per-app-tailscale-ingress.md)
- No public port exposure — ingress only via Tailscale mesh
- Per-user access control — OAuth scopes integrated with Tailscale
- Subnet routing — cluster pods accessible directly from Tailscale network
- MeshVPN — encrypted point-to-point tunnels between admin device and cluster

### Why This Matters

Zero-trust networking is the modern security boundary model. This replaces:
- ❌ Exposing services on public IPs (insecure)
- ❌ VPN clients requiring manual setup (friction)
- ✅ Tailscale mesh providing cryptographic identity + encryption by default

### How It Works

1. **Operator Installation** — Tailscale operator runs on cluster, creates `Ingress` resources
2. **Annotation-Driven** — Add `tailscale.com/expose: "true"` to Service or Ingress
3. **DNS Magic** — Tailscale assigns `.ts.net` domain based on cluster name
4. **Access Control** — OAuth policy restricts who can access via Tailscale
5. **Secure Ingress** — All traffic encrypted, no firewall rules needed

### Example: Access Grafana

```bash
# No firewall rules, no public IP exposure
# Device must be part of Tailscale network — one device per app, each at root
open https://grafana.lonk-mirfak.ts.net/
open https://argocd.lonk-mirfak.ts.net/
open https://prometheus.lonk-mirfak.ts.net/
```

### Key Files

- Operator deployment: [`platform/ts-operator/Chart.yaml`](../platform/ts-operator/Chart.yaml)
- Per-app Ingresses: each chart renders its own `tailscale-ingress.yaml` (one Ingress + device per app)
  - `homepage`, `monitoring` (`grafana` + `prometheus`), `longhorn`, `immich`, `nextcloud` (+ `collabora` from the bundled CODE subchart) — hostnames via `tailscaleIngress` values (`-dev` in dev)
  - Orphans (`argocd`, `hubble`) ship from [`platform/ts-operator/templates/infra/`](../platform/ts-operator/templates/infra/)
- Proxy→backend Cilium egress lives in `ts-operator` as `ts-operator-proxy-egress` (managed-proxy selector); no `ts-ingress` chart remains
- ADRs: [ADR-001: Tailscale Ingress Placement](./adrs/001-tailscale-ingress-placement.md), [ADR-018: Per-App Tailscale Ingresses](./adrs/018-per-app-tailscale-ingress.md) (supersedes ADR-012), [ADR-014: Cilium CNI and Identity-Aware NetworkPolicies](./adrs/014-cilium-cni-and-identity-networkpolicies.md)

---

## 🐝 eBPF Networking & Security with Cilium

### What's Implemented

**Cilium CNI (`v1.20.1`) + Gateway API `v1.2.3` with Identity-Aware NetworkPolicies**:
- **eBPF Kube-Proxy Replacement (strict)** — Service routing and load-balancing in kernel space without iptables; `socketLB: hostNamespaceOnly`, `cgroup.hostRoot: /sys/fs/cgroup`.
- **Identity-Based Segmentation** — Fine-grained `CiliumNetworkPolicy` (`cilium.io/v2`) across the 12 charts that render policies (`vault`, `velero`, `longhorn`, `monitoring`, `trivy-operator`, `ts-operator`, `valkey`, `kepler`, `rancher`, `homepage`, `immich`, `nextcloud` — see the [policy coverage table](./roadmap.md#policy-coverage-adr-014)); gated by `ciliumNetworkPolicy.enabled=true`.
- **L7 DNS Visibility & Scoping** — Egress DNS restricted to `kube-system/k8s-app=kube-dns` on UDP/TCP 53 with Cilium L7 DNS rules (`toFQDNs.matchPattern: "*"` + `rules.dns`), blocking DNS-based exfiltration while allowing MagicDNS (`*.ts.net`).
- **Zero-Trust Default Posture** — `endpointSelector: {}` default-deny per namespace; explicit allows for intra-namespace, kube-apiserver (443/6443), and Hubble relay (4244/4245).
- **Observability Integration** — Hubble relay whitelisted (`ports 4244/4245`) for real-time flow tracing (`hubble observe`).

### How It Works

1. **eBPF Datapath vs iptables** — Cilium replaces kube-proxy (`kubeProxyReplacement: strict`) with eBPF programs attached to the kernel. With `ipam: kubernetes`, Cilium owns pod address allocation and service routing end to end.
2. **Policy Lifecycle — 3-Rule Template per Namespace** — Each chart renders `platform/*/templates/cilium-networkpolicies.yaml` — `platform/kepler/templates/cilium-networkpolicy.yaml` uses the singular filename — gated by `ciliumNetworkPolicy.enabled`:
   - `allow-dns` — `endpointSelector: {}` + `toEndpoints: {k8s-app: kube-dns, k8s:io.kubernetes.pod.namespace: kube-system}` on port 53 (UDP/TCP) with `toFQDNs: [{matchPattern: "*"}]` and `rules.dns`.
    - `allow-egress` — kube-apiserver (443/6443), `hubble-relay` (4244), intra-namespace (`k8s:io.kubernetes.pod.namespace: <ns>`), plus per-app specifics (e.g., Vault Raft, Longhorn storage ports).
   - `allow-ingress` — intra-namespace and `toEntities: {host, remote-node, kube-apiserver}` + `health` probes.
3. **Identity & DNS Details** — Cilium assigns cryptographic endpoint identities (not volatile Pod IPs). Egress uses `toFQDNs` + `rules.dns` for FQDN-aware filtering and `toEntities` (`host`, `remote-node`, `kube-apiserver`) for node-level probes. `kube-apiserver` entity covers the API server regardless of IP.
4. **Hubble Observability** — Hubble parses eBPF flow events. Relay listens on `4244` (gRPC) and `4245` (Hubble UI/health); policies whitelist these ports. Verify flows with `hubble observe -n <ns> --follow` or `hubble observe --verdict DROPPED` to debug silent drops. UI exposed via its own per-chart Ingress at `https://hubble.lonk-mirfak.ts.net` (see ADR-014).
5. **Operational Notes** — New inter-service traffic must be added explicitly to the caller's `cilium-networkpolicies.yaml`. Storage data planes (Longhorn 9500/8000/8500-8503) stay unrestricted intra-namespace to avoid attachment deadlocks on ephemeral ports (ADR-014 storage invariant). Renovate automerges Cilium/Gateway API minor/patch updates like every other datasource; major bumps (Cilium included) never automerge and require manual review.

### Key Files

- Fallback (non-Cilium clusters): `platform/*/templates/networkpolicy.yaml` (`networking.k8s.io/v1`) — retained for non-Cilium clusters, not enforced when Cilium is active
- Cilium (enforced): `platform/*/templates/cilium-networkpolicies.yaml` + `apps/*/templates/` (12 charts, including kepler's singular `cilium-networkpolicy.yaml`; gated by `ciliumNetworkPolicy.enabled=true`) + `*/values.yaml` (`ciliumNetworkPolicy.enabled: true` default)
- ADRs: [ADR-014: Cilium CNI and Identity-Aware NetworkPolicies](./adrs/014-cilium-cni-and-identity-networkpolicies.md) · [Networking guide](./networking.md)

---

## 🚀 GitOps with ArgoCD App-of-Apps

### What's Implemented

**Declarative Application Lifecycle** via ArgoCD:
- App-of-Apps pattern — root application manages platform apps
- Sync-wave ordering — applications deployed in dependency order (cert-manager → vault → apps)
- Custom health probes — wait for cert-manager before deploying vault
- Idempotent bootstrap — deploy the root app, ArgoCD handles rest
- Multi-environment support — prod/dev values drive configuration

### Why This Matters

GitOps ensures:
- **Reproducibility** — Same git commit always produces same cluster state
- **Auditability** — Every change in git, every deployment traceable
- **Safety** — Dry-run, diff, and approval workflows built-in
- **Scalability** — Add applications by committing YAML, not running imperative commands

### How It Works

1. **Define Apps as YAML** — Each platform app (Vault, Longhorn, Monitoring) defined as ArgoCD `Application` resource
2. **Sync Waves** — Annotate with `argocd.argoproj.io/sync-wave: "0"` to order deployment
3. **Health Checks** — Custom Lua probes wait for dependencies (e.g., cert-manager healthy before vault starts)
4. **Deployment** — ArgoCD watches git, diffs actual vs. desired, applies changes
5. **Root App** — Single `Application` points to `gitops/` Chart, which generates all platform apps

### App Dependency Graph

Sync ordering lives in the manifests — [`gitops/templates/platform/`](../gitops/templates/platform/) and [`gitops/templates/apps/`](../gitops/templates/apps/): each file is prefixed with its wave and carries the `argocd.argoproj.io/sync-wave` annotation + `wave-policy` label. What matters operationally:

- **ts-operator** — healthy gate for everything behind it; owns the orphan argocd/hubble Ingresses
- **cert-manager / cloudnative-pg** — must be ready before apps; **Longhorn** — healthy + CSI-gated before the data layer
- **external-secrets / velero** — velero's bucket-init hook waits for ts.net DNS; NetworkPolicies scope egress to velero only
- **vault** — paused by default (ADR-017; SOPS is the live secrets path)
- **valkey** — shared cache consumed by immich (redis db 0, Bull queues) and nextcloud (redis db 1, cache + locking) over `valkey.valkey.svc.cluster.local`
- **monitoring** — Prometheus + Grafana + Loki (filesystem storage on its Longhorn PVC) + Alloy DaemonSet; owns grafana/prometheus Ingresses · **trivy-operator** — in-cluster scan every 6h, complements CI-time Trivy · **rancher** — local cluster management plane in `cattle-system` (ArgoCD stays the deploy engine, ADR-027) · **homepage** — dashboard
- **immich / nextcloud** — on CloudNativePG + shared valkey; nextcloud adds collabora (CODE editor, dedicated hostname, ADR-023)
- No `ts-ingress` chart — each chart owns its per-app Tailscale Ingress (ADR-018 + consolidation amendment)

### Key Files

- Root app: [`gitops/templates/root-prod-app.yaml`](../gitops/templates/root-prod-app.yaml)
- Platform apps: [`gitops/templates/platform/`](../gitops/templates/platform/)
  - `-2-ts-operator.yaml`, `-1-cert-manager.yaml`, `-1-cloudnative-pg.yaml`, `-1-longhorn.yaml`
  - `00-external-secrets.yaml`, `00-velero.yaml`
  - `01-vault.yaml`, `02-valkey.yaml`, `03-kepler.yaml`, `03-monitoring.yaml`, `03-trivy-operator.yaml`
  - `04-rancher.yaml`
- User apps: [`gitops/templates/apps/`](../gitops/templates/apps/) — `03-homepage.yaml`, `05-immich.yaml`, `06-nextcloud.yaml`
- Helm chart: [`gitops/Chart.yaml`](../gitops/Chart.yaml)
- Configuration: [`gitops/values.yaml`](../gitops/values.yaml) (prod) and [`gitops/values-dev.yaml`](../gitops/values-dev.yaml) (dev)
- ADR: [ADR-006: App Health and Vault Ordering](./adrs/006-app-health-and-vault-ordering.md)

---

## 📊 Observability: Prometheus + Grafana + Loki + Alloy

### What's Implemented

**Complete observability stack:**
- **Prometheus** — Metrics collection and storage (time-series database)
- **Grafana** — Dashboard and visualization engine
- **Loki** — Log aggregation (logs as a dimension, not indexed text) — SingleBinary with filesystem storage on its Longhorn PVC (moved off the RustFS S3 backend on 2026-10-26, ADR-024 amendment) and gateway (`monitoring-loki-gateway`)
- **Grafana Alloy** — Stateless DaemonSet log collector (`discovery.kubernetes` → `loki.source.kubernetes` → `loki.write` to `http://monitoring-loki-gateway.monitoring.svc.cluster.local/loki/api/v1/push` with `X-Scope-OrgID: fake`). No PVC (WAL disabled, ephemeral `/tmp/alloy`), RBAC auto-created by the alloy chart, **replaces Promtail (deprecated)**
- **Integration** — Vault metrics, ArgoCD health, Longhorn status; Loki datasource in Grafana with `X-Scope-OrgID` header
- **Secure Ingress** — All dashboards behind Tailscale zero-trust (per-app Ingress devices, ADR-018)

### Why This Matters

Observability is non-negotiable in production:
- **Debugging** — Know what's happening in the cluster at any moment
- **Alerting** — Detect issues before users notice
- **Trending** — Understand system behavior over time
- **Compliance** — Audit trail for security reviews

### How It Works

1. **Metrics Collection** — Prometheus scrapes endpoints (Vault, ArgoCD, kubelet, etc.)
2. **Time-Series Storage** — Prometheus stores metrics with timestamps
3. **Queries** — Grafana queries Prometheus via PromQL (Prometheus Query Language)
4. **Dashboards** — Pre-built dashboards show:
   - Cluster health (CPU, memory, disk)
   - Vault status (sealed/unsealed, replication, lease count)
   - ArgoCD app sync status and drift
   - Longhorn replication and volume usage
5. **Logs** — Alloy (DaemonSet) discovers pods via Kubernetes API (`discovery.kubernetes` role `pod`), tails logs via `loki.source.kubernetes`, and pushes to Loki via `loki.write` (`/loki/api/v1/push` with `X-Scope-OrgID: fake`). Loki (SingleBinary, filesystem storage on its Longhorn PVC) stores chunks via gateway. No host `varlog` mounts — Alloy uses the API, not the filesystem.
6. **Explore & LogQL** — Grafana Explore queries Loki via LogQL; dashboard Logs panels correlate metrics and logs for the same workload

### Example Dashboard

Grafana dashboard accessible at: `https://grafana.lonk-mirfak.ts.net/` (via Tailscale per-app Ingress)

Includes:
- Vault: Sealed state, rekey progress, auth method usage
- ArgoCD: App health, sync time, missed syncs
- Kubernetes: Node CPU/memory, pod count, error rates
- Longhorn: Replica count, rebuild progress, volume usage
- **Logs (Loki + Alloy):** Explore with LogQL (`{namespace="vault"}` etc.), dashboard Logs panels backed by Alloy-shipped pod logs stored by Loki on its Longhorn PVC

> Alloy is stateless — no PVC, no WAL. RBAC (`ServiceAccount` + `ClusterRole`/`ClusterRoleBinding` for pods/nodes discovery) is created automatically by the `alloy` chart (`rbac.create=true`). It replaces Promtail by design decision.

### Key Files

- Chart: [`platform/monitoring/Chart.yaml`](../platform/monitoring/Chart.yaml) — dependencies: `loki`, `kube-prometheus-stack`, `alloy` (versions pinned in `Chart.yaml`)
- Values: [`platform/monitoring/values.yaml`](../platform/monitoring/values.yaml) — Loki SingleBinary + filesystem storage on Longhorn (since 2026-10-26), Grafana Loki datasource (`X-Scope-OrgID: fake`), Alloy `discovery.kubernetes`/`loki.source.kubernetes`/`loki.write` pipeline
- Templates: [`platform/monitoring/templates/`](../platform/monitoring/templates/)
  - Prometheus config: `prometheus-configmap.yaml`
  - Grafana datasources: `grafana-datasources.yaml`
  - Loki S3 config: `loki-config.yaml`
- Application: [`gitops/templates/platform/03-monitoring.yaml`](../gitops/templates/platform/03-monitoring.yaml)
- Log collector: Alloy DaemonSet (stateless, no PVC, RBAC auto-created; replaces Promtail — deprecated) — see `platform/monitoring/values.yaml` `alloy:` block

---

## 💾 Storage: Longhorn + RustFS (external S3)

### Longhorn: Distributed Block Storage

**What it is:** Kubernetes-native block storage that turns local disks on worker nodes into a shared storage pool. This lab runs a single node, so Longhorn provides snapshots and a stable CSI interface rather than node-level redundancy.

**Why it matters:**
- Stateful workloads (databases, Vault) need persistent storage
- Longhorn provides replication and snapshots; with one node it runs a single replica (ADR-019), so node failure is still total downtime
- CSI integration — applications claim storage via PVCs

**How it works:**
1. **Node Preparation** — Every node must provide `iscsi-tools` and a kubelet mount for `/var/lib/longhorn`
2. **Disk Assignment** — Each node has a `longhorn-disk` directory
3. **Replication** — Longhorn creates replicas across nodes (`defaultReplicaCount: 1` on this single-node lab)
4. **PVC Binding** — Applications claim storage via `PersistentVolumeClaim`
5. **Storage first** — Longhorn is deployed before the data layer so storage is ready

**CSI Readiness Gate:**
```yaml
# Longhorn's CSI readiness gate ensures PVCs bind before pod starts
podSpec:
  containers: [...]
  volumeClaimTemplates:
    - name: data
      spec:
        storageClassName: longhorn
```

### RustFS: External S3-Compatible Object Storage

**What it is:** External S3-compatible object storage running outside the cluster.

**Why it matters:**
- Backup destination (Velero, `daily-full` running to `velero-homelab` — restore drill deferred to v2.0). Loki no longer stores logs here: it moved to filesystem storage on its Longhorn PVC on 2026-10-26 (ADR-024 amendment), so the `loki` bucket is abandoned, not a migration source
- Application object storage (photos, documents, etc.)
- S3 API compatibility — works with any S3 client library

**How it works:**
1. **Deployment** — Runs in a TrueNAS VM (6 GiB RAM / 6 vCPU) on the same mini PC, outside the k3s cluster
2. **S3 API** — Exposes S3-compatible endpoint at `rustfs.lonk-mirfak.ts.net`
3. **Credentials** — SOPS + age in git (Velero and CNPG S3 credentials; ADR-017 — Vault is paused)
4. **Applications** — Use standard S3 client (boto3, AWS SDK) with cluster endpoint

### Integration: Velero + RustFS (and where Loki lives now)

Velero is the remaining RustFS consumer: its BackupStorageLocation targets the `velero-homelab` bucket through the tailnet FQDN (see [`platform/velero/values.yaml`](../platform/velero/values.yaml)). Loki, by contrast, no longer touches S3 — since the 2026-10-26 cutover it stores chunks and rules on local filesystem storage (its Longhorn PVC at `/var/loki`), which also removed the RustFS credentials from the monitoring chart:

```yaml
# platform/monitoring/values.yaml — current Loki storage
loki:
  storage:
    type: filesystem
    filesystem:
      chunks_directory: /var/loki/chunks
      rules_directory: /var/loki/rules
```

### Key Files

- Longhorn deployment: [`gitops/templates/platform/-1-longhorn.yaml`](../gitops/templates/platform/-1-longhorn.yaml) (CSI-gated)
- ADR: [ADR-005: Longhorn Back to GitOps](./adrs/005-longhorn-back-to-gitops.md)

---

## 🔄 Bootstrap & Idempotency

### The Bootstrap Script

**Location:** [`bootstrap/init-gitops.sh`](../bootstrap/init-gitops.sh)

**What it does:**

1. **Validates prerequisites** — Cluster running, ArgoCD installed, kubeconfig accessible
2. **Deploys root App-of-Apps** — Single `kubectl apply` of the root ArgoCD application
3. **Ensures the Velero credentials Secret exists** — `ensureVeleroCredentials()` creates an ephemeral `velero/cloud-credentials` Secret from the `AWS_*` env when the SOPS-managed one is missing. Encrypted secrets themselves are applied out-of-band by `bootstrap/init-sops.sh`, which the `just init-prod` wrapper runs first (`just secrets-apply`); Vault bootstrap lives in `platform/vault/scripts/bootstrap-vault.sh` and runs only when Vault is re-enabled (ADR-017)
4. **Waits for readiness** — Health gates: cert-manager/Longhorn/velero healthy before later apps sync (`sync-only` leaves need only `Synced`)
5. **Status report** — Shows which apps are deploying and health status

**Idempotency:**
- Running twice is safe — script checks if root app already exists, skips if deployed
- `--force` flag reapplies even if already deployed
- Status verifier — second run acts as a health check

### Usage

```bash
# Deploy to prod
./bootstrap/init-gitops.sh prod

# Deploy to dev
./bootstrap/init-gitops.sh dev

# Force reapply (safe, idempotent)
./bootstrap/init-gitops.sh prod --force

# Read-only check (no changes)
./bootstrap/init-gitops.sh prod --check
```

### Key Concepts

- **Read-only check** — `--check` verifies the root Application without changing it
- **State verification** — Check cluster state without modifying
- **Incremental deployment** — Rerun to continue partial deployments
- **Error handling** — Clear error messages guide troubleshooting

### Key Files

- Bootstrap script: [`bootstrap/init-gitops.sh`](../bootstrap/init-gitops.sh)
- Root app definition: [`gitops/templates/root-prod-app.yaml`](../gitops/templates/root-prod-app.yaml)
- Vault init logic: [`platform/vault/scripts/bootstrap-vault.sh`](../platform/vault/scripts/bootstrap-vault.sh) (`just vault-init`); only runs when Vault is re-enabled (ADR-017). SOPS secrets application: [`bootstrap/init-sops.sh`](../bootstrap/init-sops.sh) via `just secrets-apply`, run by the `init-prod` wrapper before `init-gitops.sh`
- Documentation: [`docs/getting-started.md`](./getting-started.md)

---

## 📈 Multi-Environment Configuration

### Environment Strategy

**Two environments, one codebase:**
- **Production** (`values.yaml`) — server-level weights per ADR-019 (1 node); monitoring, Longhorn, storage
- **Development** (`values-dev.yaml`) — lighter footprint, local-path storage option

Note: Vault is paused in both environments (`vault.enabled: false`, ADR-017).

### How It Works

1. **Base Values** — `gitops/values.yaml` defines prod defaults
2. **Dev Overrides** — `gitops/values-dev.yaml` overrides for lighter footprint
3. **Branch Strategy** — Deploy from `main` (prod) or `dev` (development)
4. **Helm Templating** — Single `Chart.yaml` renders differently based on values

### Example: Vault Replicas

```yaml
# values.yaml (prod; Vault is gated off — ADR-017 — so this applies on re-enable)
vault:
  enabled: false

# values-dev.yaml (dev override)
vault:
  enabled: false
```

### Key Concept

This is **GitOps done right** — no imperative commands like `kubectl set replicas`. All configuration is version-controlled, reviewable, auditable.

---

## ✅ Validation & Quality Gates

### CI/CD Checks

Every commit runs through:

1. **YAML Lint** — Syntax validation for Kubernetes manifests
2. **Helm Lint** — Validation for Helm chart structure
3. **Helm Template** — Verify templates render without errors
4. **Values Validation** — Check that values.yaml and values-dev.yaml are valid
5. **Dry-Run** — Run `helm template` to verify manifest generation

### Local Validation

Before pushing, run locally:

```bash
# Validate Helm charts, scripts, YAML and images (no cluster required)
just validate

# Repo checks (tools, docs links, git state)
just check

# Security scan mirror of CI
just scan
```

### GitHub Actions

- **Trigger** — Every push and pull request on any branch (1 CI run; deploys are ArgoCD pull — no deploy workflow)
- **Split CI** — `ci.yaml` (validate) + `security.yaml` (Trivy images + misconfig, SARIF) against prod and dev values; separate badges so CVEs never flip CI
- **Deploy** — GitOps pull-only: ArgoCD self-manages the root app (automated + prune + selfHeal); break-glass bootstrap/secrets via `just init-prod` / `just secrets-apply`
- **Rollback** — Revert commit to rollback (ArgoCD resumes the previous manifest set)

### Key Files

- Workflows: [`.github/workflows/`](../.github/workflows/)
  - Validation: `ci.yaml` · Security: `security.yaml`
  - (No cluster-touching workflow — deploys are ArgoCD pull)
- Local mirror: [`justfile`](../justfile) — `just validate` command
- Documentation: [`docs/ci-cd.md`](../docs/ci-cd.md)

---

## 🔗 Integration Points

**This repo assumes a cluster that provides:**
- A running Kubernetes cluster
- ArgoCD already installed
- Longhorn node prerequisites satisfied (`iscsi-tools`, kubelet mounts)

This repository declares everything that runs on the cluster. It allows:
- Cluster upgrades without app redeployment
- Team division — infrastructure team vs. platform/apps team
- Reusability — apply the same GitOps layer to any Kubernetes cluster

---

**Next:** Read the [Roadmap](./roadmap.md) to understand where this is heading, or dive into specific [ADRs](./adrs/) for deep architectural decisions.
