# Operations

## Deploy

```bash
GITOPS_REPO_URL=https://github.com/you/gitops.git GITOPS_PATH=clusters/mine \
GITOPS_HTTPS_USERNAME=you GITOPS_HTTPS_TOKEN=... \
  scripts/deploy.sh
```

1. `import-image.sh` registers the schematic with the Image Factory, downloads
   `oracle-arm64.qcow2`, rewrites it with an 8 KiB cluster size, imports it with UEFI_64
   firmware and A1.Flex compatibility, and prints the image OCID. `deploy.sh` records it in
   `talos-image.auto.tfvars`. If your root module sets `talos_version` or `talos_extensions`,
   export the same values as `TALOS_VERSION` / `TALOS_EXTENSIONS`; otherwise the image follows
   the module's defaults.
2. `tofu apply` creates the network, load balancers, Bastion, bucket and nodes.
3. Once every node runs, the custom image is deleted.
4. `tunnel.sh up` opens Bastion port forwards to the internal load balancer.
5. etcd is bootstrapped on the first node; `talosctl health` waits for all control planes;
   `~/.talos/<cluster>/kubeconfig` points at `https://127.0.0.1:6443`.
6. `bootstrap-argocd.sh` installs Argo CD and the App of Apps. Keep `ARGOCD_CHART_VERSION`
   equal to the version your Argo CD Application pins.

## Access

```bash
scripts/tunnel.sh up        # localhost:6443 (Kubernetes) and localhost:50000 (Talos)
export TALOSCONFIG=~/.talos/<cluster>/talosconfig KUBECONFIG=~/.talos/<cluster>/kubeconfig
talosctl --nodes 10.0.1.10 dashboard
kubectl get nodes
scripts/tunnel.sh down
```

Sessions last up to three hours (`SESSION_TTL`). For day-to-day kubectl without Bastion, run
the Tailscale operator with `apiServerProxyConfig` and use `tailscale configure kubeconfig`.

### talosctl over Tailscale

With `tailscale_auth_key` set (and `siderolabs/tailscale` in `talos_extensions`), every node
runs Sidero's official tailscale extension, in the host network and independent of Kubernetes,
and joins the tailnet as `<cluster>-<node>`. The `talosconfig_tailnet` output (written by
`deploy.sh` to `~/.talos/<cluster>/talosconfig-tailnet`) uses those names as endpoints; each
node's Talos API certificate carries them (with `tailscale_tailnet`, the FQDNs too):

```bash
export TALOSCONFIG=~/.talos/<cluster>/talosconfig-tailnet
talosctl --nodes 10.0.1.10 dashboard   # proxied by the endpoint node, as through Bastion
```

- **The key**: reusable, pre-authorized and tagged, so the nodes are tagged devices without key
  expiry. A node uses it only for its first login (`TS_AUTH_ONCE`): its tailnet state lives in
  `/var/lib/tailscale` on EPHEMERAL, which reboots and upgrades keep. An expired key only stops
  new or replaced nodes from joining; mint a new one and `tofu apply` before replacing a node.
- **Who can reach the Talos API** is up to the tailnet policy for the key's tag; the API still
  requires the talosconfig's client certificate.
- **A replaced or rebuilt node** registers under its name only once the old device is gone,
  otherwise it becomes `<name>-1`, which its certificate doesn't carry. `replace-node.sh` deletes
  the old device before recreating the instance, and `deploy.sh` deletes offline devices under
  the nodes' names (a rebuild's leftovers) before the nodes boot, both through
  `scripts/tailscale-forget.sh`. They need an OAuth client with the `devices:core` scope in
  `TAILSCALE_OAUTH_CLIENT_ID` / `TAILSCALE_OAUTH_CLIENT_SECRET` (or `TAILSCALE_API_KEY`; a value
  may be `file:<path>`, as for the Tailscale Terraform provider). Without them they print the
  devices to delete by hand and carry on. The scripts read your root module's outputs: re-export
  `tailscale_device_names` (and `talosconfig_tailnet`) as `example/main.tf` does.
- **Turning it on for a running cluster**: `tofu apply`, `scripts/apply-config.sh` (the
  extension's config and the certificate names, no reboot), then reinstall each node with the
  new installer at its current version, one at a time (below).

## Upgrades

Running clusters are upgraded in-cluster, not by Terraform: `talos_version` and
`kubernetes_version` only set what new nodes start with.

- **Talos:** a tuppr `TalosUpgrade` with the installer image
  (`tofu output installer_image`, with the target version). One node at a time, drained.
  Step through every minor's latest patch; never skip a minor.
- **Kubernetes:** a tuppr `KubernetesUpgrade`. The target must be supported by the running
  Talos minor.
- **Extensions:** changing `talos_extensions` changes the schematic, and so the installer image.
  `scripts/apply-config.sh` writes it into each node's `install.image`, which tuppr's next
  `TalosUpgrade` follows. tuppr doesn't reinstall a node already at the target version, so to
  roll an extension out now, reinstall each node at its current version, one at a time:
  `talosctl -n <ip> upgrade --image "$(tofu output -raw installer_image)"` (talosctl cordons and
  drains it, reboots, and keeps EPHEMERAL), and wait for the node and its Longhorn volumes to
  be healthy before the next.
- **Machine-config changes** (patches, Talos inputs): the instances ignore user_data changes,
  so apply the rendered config to running nodes with `scripts/apply-config.sh` (tunnel up,
  `TF_DIR` set; `DRY_RUN=true` shows the change first). It goes one node at a time with
  `--mode no-reboot` and refuses a node whose Kubernetes or Talos version differs from the
  rendered one: set `talos_version` / `kubernetes_version` to what tuppr rolled out first.

## Resource metrics

`kubelet_serving_certificates = true` makes each kubelet request its serving certificate from the
cluster CA (Talos's documented setup for metrics-server), so metrics-server verifies the kubelets
instead of running with `--kubelet-insecure-tls`. Something must approve the CSRs: deploy
[kubelet-csr-approver](https://github.com/postfinance/kubelet-csr-approver) from your GitOps
repository first (`providerRegex` matching the node names, `providerIpPrefixes` the private
subnet, `bypassDnsResolution: true`), then `tofu apply` and `scripts/apply-config.sh` (a kubelet
restart, no reboot). Until a node's CSR is approved, `kubectl logs`/`exec` on it fail.

## Control-plane check

[gitops/control-plane-gate](../gitops/control-plane-gate) is a daily CronJob for your GitOps
repository: etcd leader elections against node reboots, slow fdatasync warnings per node and
control-plane restarts over 24 hours, posted to an Apprise endpoint (a warning when out of
bounds). It reads etcd with a Talos ServiceAccount limited to `os:reader`, so add `os:reader`
to `talos_api_access_roles` and `control-plane-gate` to `talos_api_access_namespaces`. Use it as
a remote base pinned to a release; its README shows the overlay.

## Backups

- **etcd:** talos-backup, from your GitOps repository, to `<cluster>-backups/etcd/`
  (S3 endpoint `https://<namespace>.compat.objectstorage.<region>.oraclecloud.com`, a
  bucket-scoped Customer Secret Key). talos-backup never deletes a snapshot: the bucket's
  lifecycle rule expires `etcd/` objects after `etcd_backup_retention_days` (14). Restore:
  `talosctl bootstrap --recover-from <snapshot>` on a fresh first node.
- **Longhorn:** a BackupTarget pointing at `s3://<cluster>-backups@<region>/longhorn`. Set its
  `pollInterval` to a day: every poll lists the bucket, and 5-minute polling exceeds the free
  50,000 requests a month.
- **Boot volumes:** weekly, kept a week.

## Replace a node

```bash
scripts/tunnel.sh up
scripts/replace-node.sh server-1
```

It removes the node's etcd member, recreates the instance from a fresh image (same name and
IP), waits for it to rejoin, and deletes the image. Longhorn rebuilds that node's replicas.

## Tear down

`tofu destroy` removes everything the module created. The bucket must be empty first (it is
versioned: delete every object version).
