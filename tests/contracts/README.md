# Per-app contracts

One declarative YAML file per app under `tests/contracts/`
(`tests/contracts/<app>.yaml`), checked by
`scripts/check-app-contracts.sh`. To put another app under contract, add
one file — no script or workflow changes needed.

Two failure classes are covered:

1. **Clean render (CI-safe)** — the chart renders from a pristine temp
   copy with freshly built dependencies and values-schema validation
   enabled. This reproduces the clean-checkout failure mode (an external
   schema `$ref`, lockfile drift, gitignored vendored deps) that passes
   locally but breaks ArgoCD/CI.
2. **Stateful upgrade guard** — apps whose image bump needs a manual
   database upgrade (Nextcloud: `php occ upgrade`) must declare how that
   upgrade runs. CI structurally requires the declaration; the runtime
   mode (local, needs a cluster) probes the live app and fails while an
   upgrade is pending. GitHub CI has no cluster access, so the runtime
   probe never runs in CI.

## Schema

```yaml
app: nextcloud              # required; must equal the file name (tests/contracts/nextcloud.yaml)
chart: apps/nextcloud       # required; chart path relative to the repo root
values:                     # optional; values files (relative to repo root), applied in order
  - apps/nextcloud/values.yaml
render:                     # optional
  namespace: nextcloud      # release namespace for helm template (default: app)
  schema_validation: true   # default true; false adds --skip-schema-validation
  contains:                 # optional; substrings the rendered output must contain
    - "port: 3000"          # (no commas; use for ingress hosts, ports)
  # image_from_values: image # optional; dotted key into the values files
  #   (first file resolving it to a string wins) whose value is prepended
  #   to contains. Use for image refs: Renovate bumps tag+digest in
  #   values, so a literal image pin in contains fails every bump.
# database_upgrade:         # optional; stateful apps whose image bump may
#   required_on_image_bump: true   #   need a DB upgrade
#   mechanism: entrypoint-hook     # optional; automatic in-pod upgrade (see
#                                  #   rule below). Owns the guard when set:
#                                  #   the hook must be found in the chart.
#   namespace: nextcloud        # manual fallback (runtime message) when no
#   deployment: nextcloud       #   mechanism is declared, or when mechanism
#   command: "php occ upgrade"  #   is set: command the probe prints to run
runtime_probe:              # optional; only used by --runtime mode
  namespace: nextcloud      # defaults to database_upgrade.namespace
  deployment: nextcloud     # defaults to database_upgrade.deployment
  command: "php occ status" # required when runtime_probe is declared
  fail_when_true:           # probe output fields ("name: value" lines);
    - maintenance           #   any parsing as "true" means upgrade pending
    - needsDbUpgrade
```

Unknown keys are rejected so typos in a contract fail loudly instead of
silently disabling a check.

### Upgrade-guard rule (structural, CI)

If `database_upgrade.required_on_image_bump: true`, the contract must
declare `database_upgrade.command` + `namespace` + `deployment`, **or**
the chart itself must contain an upgrade mechanism: a Helm
`pre-upgrade`/`post-upgrade` hook in `templates/` or `values*.yaml`
whose file also runs an upgrade/migrate command outside comments and
the hook annotation. The runtime declaration is preferred — a hook
only counts when it actually performs the app upgrade (e.g. a Job
running the upgrade command), not any unrelated post-upgrade Job.

When `database_upgrade.mechanism: entrypoint-hook` is declared, that
automatic mechanism owns the guard: the command declaration alone no
longer satisfies it. The checker requires an entrypoint hook stage
(`pre-upgrade`/`post-upgrade`/`before-starting` key) or a Helm
pre/post-upgrade hook in the chart's `templates/` or `values*.yaml`
whose file runs an upgrade/migrate command outside comments — e.g.
the upstream nextcloud chart's `nextcloud.hooks.<stage>` scripts,
mounted by the chart at `/docker-entrypoint-hooks.d/<stage>/helm.sh`
(nextcloud's contract uses `pre-upgrade` + `before-starting`; see the
comment in `apps/nextcloud/values.yaml` for why both stages). Removing
or commenting out the hook script therefore fails CI. Any
`command`/`namespace`/`deployment` kept alongside `mechanism` is the
manual fallback printed by `--runtime` when a probe still finds an
upgrade pending.

## Modes

- `scripts/check-app-contracts.sh` (default, CI-safe): parse + structural
  validation, upgrade-guard check, then render every contracted chart
  from a pristine temp copy (dependency build in `mktemp`, never in the
  tree). Also available as `just validate-contracts`.
- `scripts/check-app-contracts.sh --runtime` (local, requires
  `kubectl`): structural validation plus, for each contract with a
  `runtime_probe`, `kubectl -n <ns> exec deployment/<dep> -- <command>`
  against the live cluster. Fails while a `fail_when_true` field is
  `true` and prints the contract's `database_upgrade.command` to run.
