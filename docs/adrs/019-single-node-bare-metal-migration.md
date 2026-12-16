# ADR-019: Single-Node Bare-Metal Migration (3w to 1w Topology)

**Status:** Accepted · **Date:** 2026-09-26 · **Deciders:** Seom88 · **Related:** [ADR-016](016-two-node-prod-trial.md), [ADR-015](015-lean-cpu-sizing-homelab-vs-datacenter.md) (deprecated 2026-10-10)

> **Outcome:** cluster reduced from 3 workers to 1 worker. Vault standalone (1 replica), Longhorn 1 replica, all podAntiAffinity commented out. Motivation: resource savings and migration from k8s-on-VM to bare metal.

## Context

The homelab runs on 3 worker VMs. The user plans to migrate to bare metal with a single node to reduce resource consumption and simplify the infrastructure. The goal is to maintain pod-level HA where possible while accepting that true multi-node HA is no longer available.

## Decision

| Component | Before (3 nodes) | After (1 node) | Rationale |
|---|---|---|---|
| Vault server | 3 replicas (Raft) | **1 replica** (standalone) | Raft quorum requires ≥3 nodes; with 1 node, standalone is the only option. Autounseal covers restarts. |
| Vault injector | 2 replicas | **2 replicas** | Stateless webhook; zero-downtime restarts. |
| Immich server | 1 replica | **1 replica** | Unchanged. |
| Immich machine-learning | 1 replica | **1 replica** | GPU workload — only 1 GPU available on single node. |
| Homepage | 1 replica | **2 replicas** | Stateless dashboard; zero-downtime restarts. |
| Grafana | 1 replica (default) | **2 replicas + shared CNPG Postgres** | Stateful (SQLite by default): 2 replicas on SQLite caused the 401 `user token not found` login loop. Zero-downtime restarts kept via the shared `grafana-database` cluster (in platform/monitoring, wave 3; operator at wave -1). |
| Alertmanager | 1 replica | **2 replicas** | Stateless alerting; zero-downtime restarts. |
| Loki gateway | 1 replica (default) | **1 replica** | Chart's hard `podAntiAffinity` cannot be disabled via `affinity: {}` (Helm deep-merge preserves it); 2 replicas unschedulable on single node. Zero-downtime restarts lost. |
| Loki singleBinary | 1 replica | **1 replica** | Stateful, 1 PVC. |
| Longhorn `longhorn-prod` | 3 replicas | **1 replica** | No distribution possible; snapshots + S3 backups retained. |
| Longhorn default | 2 replicas | **1 replica** | Idem. |
| `podAntiAffinity` | Active (required + preferred) | **Commented out** where possible; **replicas reduced to 1** where chart hard-codes it (Loki gateway) | Cannot be satisfied with a single `kubernetes.io/hostname` topology key. Loki chart's affinity survives `affinity: {}` due to Helm deep-merge; `null` also fails. Only fix: reduce replicas to 1. |

## Tradeoffs

### Lost
- **Multi-node HA**: node failure = total downtime. No pod redistribution.
- **Raft quorum**: Vault loses consensus; standalone mode only.
- **Longhorn distributed storage**: no replica redundancy; data loss if disk fails without backup.
- **Rolling updates**: no zero-downtime node drains.

### Retained
- **Pod restart**: kubelet restarts failed pods on the same node.
- **PDBs**: protect against voluntary disruptions (upgrades, drains).
- **Longhorn snapshots**: local fast recovery.
- **Longhorn S3 backups** (RustFS): off-cluster disaster recovery.
- **Velero backups**: cluster-level recovery.

### GPU / Immich ML
- Single node = single GPU. `machine-learning` stays at 1 replica.
- If GPU is added later, 2 replicas of ml are not feasible (only 1 GPU).

### Future: Second Disk for Longhorn
- If a second physical disk is added to the node, Longhorn can run 2 replicas with `replicaDiskSoftAntiAffinity: false`, placing each replica on a different disk.
- This provides **disk-level redundancy** within the same node (survives single disk failure, not node failure).
- Currently: 1 disk → 1 replica. Future: 2 disks → 2 replicas possible.

### Future: iSCSI with TrueNAS
- TrueNAS can expose iSCSI LUNs to Kubernetes as additional storage.
- Currently TrueNAS is limited to **backups only** (Velero BSL, Longhorn S3 backup target).
- If iSCSI is adopted in the future, it could provide:
  - Additional Longhorn disks (via iSCSI) for multi-disk redundancy.
  - Alternative storage class for workloads that need block storage without Longhorn replication.
- Not implemented now: adds complexity (iSCSI initiator, network config, TrueNAS dependency).

## Changes

| File | Change |
|---|---|
| `platform/vault/values.yaml` | `injector.replicas: 2→1`, `server.ha.replicas: 3→1`, both `affinity` blocks commented |
| `apps/immich/values.yaml` | Both `podAntiAffinity` blocks (server + ml) commented |
| `platform/longhorn/templates/storageclass.yaml` | `numberOfReplicas: "3"→"1"` |
| `platform/longhorn/values.yaml` | `defaultReplicaCount: 2→1`, `defaultClassReplicaCount: 2→1` |

## Rollback

1. Revert `server.ha.replicas` to `3` in `platform/vault/values.yaml`.
2. Revert `injector.replicas` to `2`.
3. Uncomment both `affinity` blocks in `platform/vault/values.yaml`.
4. Revert `numberOfReplicas` to `"3"` in `platform/longhorn/templates/storageclass.yaml`.
5. Revert `defaultReplicaCount` and `defaultClassReplicaCount` to `2` in `platform/longhorn/values.yaml`.
6. Uncomment both `affinity` blocks in `apps/immich/values.yaml`.
7. Scale back to 3 worker nodes in the infra repo.

## Next steps

- [ ] Apply changes via ArgoCD sync.
- [ ] Verify Vault unseals (autounseal CronJob).
- [ ] Verify Longhorn volumes are healthy with 1 replica.
- [ ] Test backup/restore cycle (Longhorn → RustFS).
- [ ] Monitor resource usage on single node.

---

## Amendment 2026-10-10: Topology Live — "Resource Savings" Motivation Retired

**Status:** Accepted · **Date:** 2026-10-10 · **Deciders:** Seom88 · **Amends:** Context and motivation only · **Related:** [ADR-015](015-lean-cpu-sizing-homelab-vs-datacenter.md) (deprecated the same day)

This ADR described a destination; this amendment records the destination as it actually runs. Measured 2026-10-10 with `kubectl get nodes -o wide` and `kubectl top nodes`.

### Live topology

| Host | Role | Verified capacity |
|---|---|---|
| `aleph` — AlmaLinux 10.2 (Lavender Lion), kernel `6.12.0-211.64.1.el10_2.x86_64`, k3s `v1.36.5`, containerd `2.3.4`, roles `control-plane,etcd` | The single Kubernetes node — every workload in this repo | **12 CPU, ~31 GiB allocatable RAM** (`32464324Ki`) |
| TrueNAS (companion host, 6 GB) | Backups only — Velero BSL and Longhorn/RustFS S3 target; unchanged from the main ADR | Not observable from the cluster |
| Second AlmaLinux companion host (2 GB) | Serves the RustFS S3 endpoint behind `rustfs.lonk-mirfak.ts.net` (`100.89.39.31`, verified resolvable and reachable from the tailnet); not a Kubernetes node | Not observable from the cluster |

The k3s allocation is tracked as ~24 GB; the node's own `MemTotal` reports ~31 GiB allocatable. The measured figure governs sizing decisions, and the ~24 GB figure is a VM-sizing artifact — record both so a future reader does not re-derive capacity from the wrong one.

### Measured at rest

| Resource | In use | Of capacity | Headroom |
|---|---|---|---|
| CPU | 5.4 cores (45%) | 12 cores | ~6.5 cores |
| RAM | ~19.9 Gi (62%) | ~31 GiB allocatable | ~12.5 GB |

### Consequences

- **The "reduce resource consumption" motivation is retired.** The single node is what the hardware is, not an optimization. Any future sizing decision is evidence-driven — CPU throttling, OOMKills, scheduling pressure — never thrift. See the ADR-015 deprecation, same day.
- **Node-level redundancy is unchanged and remains the accepted cost.** The node is not resource-constrained, but a node failure is still total downtime, and a second physical disk is still the only redundancy upgrade available inside this box (main ADR, *Future: Second Disk for Longhorn*).
- **Nothing else changes.** Vault standalone at 1 replica, Longhorn at 1 replica, Loki gateway at 1 replica, PDBs for voluntary disruptions, and off-cluster backups all stand exactly as decided. This amendment changed no values.

---

## Amendment 2026-10-18: Factual Corrections to the Live Topology

**Status:** Accepted · **Date:** 2026-10-18 · **Deciders:** Seom88 · **Amends:** topology records only · **Related:** [ADR-025](025-solar-energy-aware-operations.md)

The 2026-10-10 amendment above was written without the operator's full context, and two of its topology rows do not describe this environment as it actually runs. This correction fixes the record; no decision in the main ADR changes.

### Corrections

| Amendment 2026-10-10 stated | Reality |
|---|---|
| "Second AlmaLinux companion host (2 GB) serves the RustFS S3 endpoint" | **No companion host exists.** There is exactly one physical machine. |
| "TrueNAS (companion host, 6 GB)" — a separate host, not observable from the cluster | **TrueNAS runs as a guest VM on `aleph` itself**, granted 6 GiB RAM and 6 vCPUs, and serves the RustFS S3 endpoint over the tailnet |
| "The ~24 GB figure is a VM-sizing artifact" | The ~24 GB k3s allocation is explained by the **TrueNAS VM reservation** (~6 GiB + hypervisor overhead on the 32 GiB host) — there was no artifact, the two numbers are consistent with one host |
| (not stated) | TrueNAS holds **two 2.5" HDDs** (physical), plus the node's internal NVMe |

### Corrected topology

| Host | Role |
|---|---|
| `aleph` — ThinkCentre M920q, AlmaLinux 10.2, i7-8700T (6C/12T, 35W TDP), 32 GiB RAM, Intel UHD 630 iGPU | The single physical machine: k3s control-plane/etcd/worker for every workload in this repo, **and the hypervisor host of the TrueNAS VM** (RustFS S3 endpoint; Velero BSL and Longhorn backup target) |

### Why this matters beyond the record

This correction was triggered by the solar-energy programme ([ADR-025](025-solar-energy-aware-operations.md)): the cluster is powered by a 200W panel + 768Wh battery and must fit a daily energy budget, so host topology, virtualisation overhead, and disk types are no longer trivia — they are the inputs to every future sizing and power decision. [ADR-019](019-single-node-bare-metal-migration.md)'s "evidence-driven, never thrift" clause now has the measurement layer it always demanded (Kepler, wave 3).

---

## Amendment 2026-12-16: Host OS Migration AlmaLinux → Debian

**Status:** Accepted · **Date:** 2026-12-16 · **Deciders:** Seom88 · **Amends:** host OS records only · **Related:** [ADR-015](015-lean-cpu-sizing-homelab-vs-datacenter.md)

The `aleph` host was migrated from AlmaLinux 10.2 to Debian. Provisioning lives in the separate Ansible repository (not this GitOps repo); the migration completed successfully there. The dated snapshots above (2026-10-10/2026-10-18) are left untouched as the record of their time — this amendment supersedes only their OS rows: wherever they say "AlmaLinux 10.2", read "Debian". The decision itself and the corrected single-machine topology (one physical host, TrueNAS VM guest on `aleph`, single-node k3s) are OS-independent and unchanged. Living documents (`README.md`, `docs/roadmap.md`, the Homepage node tile) were updated to match; nothing in this repository's code depended on RHEL-family specifics (no `dnf`/`firewalld`/SELinux/`/etc/os-release` assumptions), so no chart, script, or bootstrap change was required.
