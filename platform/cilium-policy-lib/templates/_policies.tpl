{{/*
cilium-policy-lib — shared CiliumNetworkPolicy boilerplate (ADR-014).

Renders the standard trio per consumer namespace:
  <chart>-allow-dns      DNS egress (kube-dns 53 UDP/TCP + rules.dns "*")
  <chart>-allow-egress   apiserver / intraNamespace / clusterPorts / extra / hubble
  <chart>-allow-ingress  intraNamespace / extra / probes / scrape

Consumers add this chart as a file:// dependency and include
"cilium-policy-lib.policies" from their cilium-networkpolicies.yaml. All
defines run in the parent chart's values context:

  ciliumNetworkPolicy.enabled       gate for the umbrella (required)
  ciliumNetworkPolicy.namespace     ns for k8s selectors + metadata.namespace
  ciliumNetworkPolicy.dns           render allow-dns unless explicitly false
  ciliumNetworkPolicy.syncWave      optional argocd.argoproj.io/sync-wave
  egress.apiserver                  kube-apiserver 443/6443 (bool)
  egress.hubble                     hubble-relay 4244, kube-system (bool)
  egress.intraNamespace             false | true (unrestricted) | [ports]
  egress.clusterPorts               toEntities: [cluster] + [ports]
  egress.extra                      extra full egress rules (raw list)
  ingress.intraNamespace            false | true (unrestricted) | [ports]
  ingress.probes                    false | true | [ports]; entities
                                    host + remote-node + kube-apiserver
  ingress.extra                     extra full ingress rules (raw list)
  ingress.scrape                    {enabled, fromNamespace, ports}

Port lists are TCP strings ("3100"). A bool `true` on intraNamespace/probes
means unrestricted (no toPorts); a list narrows to those ports. Rule order
inside each policy is fixed: egress = apiserver, intraNamespace, clusterPorts,
extra, hubble; ingress = intraNamespace, extra, probes, scrape.
*/}}

{{- define "cilium-policy-lib.dns" -}}
{{- $cn := .Values.ciliumNetworkPolicy }}
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: {{ .Chart.Name }}-allow-dns
  namespace: {{ $cn.namespace }}
  {{- if $cn.syncWave }}
  annotations:
    argocd.argoproj.io/sync-wave: {{ $cn.syncWave | quote }}
  {{- end }}
spec:
  endpointSelector: {}
  egress:
    - toEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: kube-system
            k8s:k8s-app: kube-dns
      toPorts:
        - ports:
            - port: "53"
              protocol: UDP
            - port: "53"
              protocol: TCP
          rules:
            dns:
              - matchPattern: "*"
{{- end }}

{{- define "cilium-policy-lib.egress" -}}
{{- $cn := .Values.ciliumNetworkPolicy }}
{{- $eg := $cn.egress | default dict }}
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: {{ .Chart.Name }}-allow-egress
  namespace: {{ $cn.namespace }}
  {{- if $cn.syncWave }}
  annotations:
    argocd.argoproj.io/sync-wave: {{ $cn.syncWave | quote }}
  {{- end }}
spec:
  endpointSelector: {}
  egress:
    {{- if $eg.apiserver }}
    - toEntities:
        - kube-apiserver
      toPorts:
        - ports:
            - port: "443"
              protocol: TCP
            - port: "6443"
              protocol: TCP
    {{- end }}
    {{- if $eg.intraNamespace }}
    - toEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: {{ $cn.namespace }}
      {{- if kindIs "slice" $eg.intraNamespace }}
      toPorts:
        - ports:
          {{- range $eg.intraNamespace }}
            - port: {{ . | quote }}
              protocol: TCP
          {{- end }}
      {{- end }}
    {{- end }}
    {{- if $eg.clusterPorts }}
    - toEntities:
        - cluster
      toPorts:
        - ports:
          {{- range $eg.clusterPorts }}
            - port: {{ . | quote }}
              protocol: TCP
          {{- end }}
    {{- end }}
    {{- range $eg.extra }}
    - {{ toYaml . | nindent 6 }}
    {{- end }}
    {{- if $eg.hubble }}
    - toEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: kube-system
            k8s:k8s-app: hubble-relay
      toPorts:
        - ports:
            - port: "4244"
              protocol: TCP
    {{- end }}
{{- end }}

{{- define "cilium-policy-lib.ingress" -}}
{{- $cn := .Values.ciliumNetworkPolicy }}
{{- $in := $cn.ingress | default dict }}
{{- $sc := $in.scrape | default dict }}
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: {{ .Chart.Name }}-allow-ingress
  namespace: {{ $cn.namespace }}
  {{- if $cn.syncWave }}
  annotations:
    argocd.argoproj.io/sync-wave: {{ $cn.syncWave | quote }}
  {{- end }}
spec:
  endpointSelector: {}
  ingress:
    {{- if $in.intraNamespace }}
    - fromEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: {{ $cn.namespace }}
      {{- if kindIs "slice" $in.intraNamespace }}
      toPorts:
        - ports:
          {{- range $in.intraNamespace }}
            - port: {{ . | quote }}
              protocol: TCP
          {{- end }}
      {{- end }}
    {{- end }}
    {{- range $in.extra }}
    - {{ toYaml . | nindent 6 }}
    {{- end }}
    {{- if $in.probes }}
    - fromEntities:
        - host
        - remote-node
        - kube-apiserver
      {{- if kindIs "slice" $in.probes }}
      toPorts:
        - ports:
          {{- range $in.probes }}
            - port: {{ . | quote }}
              protocol: TCP
          {{- end }}
      {{- end }}
    {{- end }}
    {{- if $sc.enabled }}
    - fromEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: {{ $sc.fromNamespace | default "monitoring" }}
      {{- if $sc.ports }}
      toPorts:
        - ports:
          {{- range $sc.ports }}
            - port: {{ . | quote }}
              protocol: TCP
          {{- end }}
      {{- end }}
    {{- end }}
{{- end }}

{{- define "cilium-policy-lib.policies" -}}
{{- $cn := .Values.ciliumNetworkPolicy | default dict }}
{{- if $cn.enabled }}
{{- if ne (toString $cn.dns) "false" }}
{{ include "cilium-policy-lib.dns" . }}
---
{{- end }}
{{ include "cilium-policy-lib.egress" . }}
---
{{ include "cilium-policy-lib.ingress" . }}
{{- end }}
{{- end }}