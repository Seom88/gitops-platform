# cilium-policy-lib

Shared library chart (ADR-014): renders the standard `CiliumNetworkPolicy`
trio per consumer namespace — `<chart>-allow-dns`, `<chart>-allow-egress`,
`<chart>-allow-ingress` — deny-by-default (`endpointSelector: {}`), gated by
`.Values.ciliumNetworkPolicy.enabled`.

## Consuming

Add the dependency (`apps/*` → `file://../../platform/cilium-policy-lib`,
`platform/*` → `file://../cilium-policy-lib`) and include the umbrella in
`templates/cilium-networkpolicies.yaml`:

```yaml
{{- include "cilium-policy-lib.policies" . }}
```

## Values

```yaml
ciliumNetworkPolicy:
  enabled: true
  namespace: nextcloud        # k8s selectors + metadata.namespace
  syncWave: "-1"              # optional argocd sync-wave annotation
  dns: true                   # kube-dns 53 UDP/TCP + rules.dns "*" (false omits it)
  egress:
    apiserver: true           # kube-apiserver 443/6443
    hubble: true              # hubble-relay 4244 (kube-system)
    intraNamespace: ["5432", "8000"]  # false | true (unrestricted) | [ports]
    clusterPorts: []          # toEntities: [cluster] + [ports]
    extra: []                 # full extra egress rules (raw list)
  ingress:
    intraNamespace: ["80", "5432", "8000"]
    probes: ["80", "9980"]    # host + remote-node + kube-apiserver
    extra: []                 # full extra ingress rules (raw list)
    scrape:
      enabled: true
      fromNamespace: monitoring
      ports: ["8000", "9187"]
```

Port lists are TCP strings. `intraNamespace`/`probes` accept `true` for
unrestricted (no `toPorts`) or a list to narrow. Custom policies that do not
fit the trio (e.g. `grafana-database-networkpolicy.yaml`, backup→S3 rules)
stay hand-written in the consuming chart.