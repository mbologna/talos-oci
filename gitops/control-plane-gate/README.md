# control-plane-gate

A daily CronJob that reports whether a talos-oci control plane holds up on small A1 nodes: over
the last 24 hours, etcd leader elections against node reboots, etcd's `slow fdatasync` warnings
per node, and restarts of the API server, controller manager and scheduler. These are the checks
[docs/design.md](../../docs/design.md) ("Running below the 2-core minimum") judges the default
layout by. It posts one summary a day to an [Apprise API](https://github.com/caronc/apprise-api)
endpoint: tagged `info` when every number is within bounds, a `warning` (its title starting
with 🟠, since chat clients don't show the type) when elections or restarts outnumber reboots or
a node logged more than `MAX_SLOW_FDATASYNC` (50) slow syncs. With `APPRISE_REPORT_URL` set (the
CronJob's last env entry, empty by default), the quiet days and the first run go there instead,
such as a silent reports channel, and only the warnings to `APPRISE_URL`. It
keeps its counters in the ConfigMap `control-plane-gate`; the first run only saves a baseline.

It reads etcd through the Talos API with a Talos ServiceAccount limited to `os:reader`, so the
module must allow it:

```hcl
talos_api_access_roles      = ["os:reader"]          # plus any roles you already use
talos_api_access_namespaces = ["control-plane-gate"] # likewise
```

Use it from your GitOps repository as a remote base pinned to a release, and set the cluster
name, the Apprise URL, egress to that URL, and the talosctl image to your Talos release:

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - https://github.com/mbologna/talos-oci//gitops/control-plane-gate?ref=vX.Y.Z
  - allow-apprise-egress.yaml   # a NetworkPolicy in control-plane-gate for your Apprise
patches:
  - target: {kind: CronJob, name: control-plane-gate}
    patch: |-
      - op: replace
        path: /spec/jobTemplate/spec/template/spec/containers/0/env/0/value
        value: my-cluster
      - op: replace
        path: /spec/jobTemplate/spec/template/spec/containers/0/env/1/value
        value: http://apprise.apprise.svc.cluster.local:8000/notify/alerts
      - op: replace
        path: /spec/jobTemplate/spec/template/spec/volumes/1/image/reference
        value: ghcr.io/siderolabs/talosctl:v1.14.7
```

Don't set a kustomization-wide `namespace`: one Role lives in `kube-system`. The talosctl binary
comes from its image as an image volume (Kubernetes 1.35 or later).
