# Design

## Free allowance

A Pay As You Go tenancy gets 3,000 A1 OCPU-hours and 18,000 GB-hours a month free (Oracle's
price list, parts B93297 and B93298): 4 OCPU / 24 GB around the clock. A tenancy that was never
upgraded gets half. The rest of the budget: 200 GB of block storage (boot volumes included),
5 volume backups, one network load balancer, one 10 Mbps flexible load balancer, Object
Storage (10 GB Standard + 10 GB Infrequent Access + 10 GB Archive on paid tenancies, 50,000
requests a month). `checks.tf` warns when a plan exceeds the A1 or block allowances
(`a1_free_ocpus`, `a1_free_memory_gbs`).

## Topology

Three control planes with etcd: 2 OCPU / 8 GB, 1 / 8 and 1 / 8. It is the only layout on 4 OCPUs
with a real etcd quorum that uses every OCPU. Losing or rebooting any one node keeps the
Kubernetes API, the ingress and the Longhorn volumes (two replicas on different nodes) up.

Alternatives, scored on HA, free-allowance use, room for apps, cost risk, simplicity and
security:

| Layout | Why not |
|---|---|
| Three control planes of 1 / 8 each | Leaves an OCPU unused |
| Three control planes + one worker, 1 / 6 each | A fourth node of overhead, smaller boot volumes (fewer IOPS for etcd), no HA gain |
| One node, 4 / 24 | The most room for apps and the simplest, but every reboot is an outage |
| One control plane 2 / 12 + one worker 2 / 12 | At Talos's documented minimum, but the control plane is a single point of failure |

### Running below the 2-core minimum

Sidero documents at least 2 cores and 2 GiB for a control plane (4 cores, 4 GiB and a 100 GiB
disk recommended); the two smaller nodes have one core (1 A1 OCPU), 8 GB and 66-67 GB. The
machine config compensates: etcd heartbeat 500 ms and election timeout 5 s (stalls ride out
instead of becoming elections), leader-election leases of 60/40/10 s for the controller manager
and scheduler (with the defaults both lost their lease whenever an I/O burst stalled a 1-OCPU
node), kubelet reservations, a lower API server in-flight limit, and a 32 MiB dirty-page budget
(`vm.dirty_bytes`) so a big writer on the shared boot volume is throttled to the disk's speed
instead of queueing seconds of writeback ahead of etcd's fsync. Heavy controllers should
prefer the 2-OCPU node.

The layout holds if, over 7 days: no etcd leader change outside reboots, etcd WAL fsync p99
under 100 ms, no `leaderelection lost` in the control-plane logs, and almost no API server 5xx.
[gitops/control-plane-gate](../gitops/control-plane-gate) reports the first three daily. If it
doesn't hold, rebuild as one 4 / 24 node, or as one control plane plus one worker.

### CPU requests on the 1-OCPU nodes

Real load is low (measured on a live cluster, 2026-11-30: all pods together about 270m, each
node 180-260m busy, etcd included), but CPU *requests* are what scheduling counts, and Talos's
own components reserve most of a small node: the API server 200m, flannel 200m, kube-proxy
100m, the controller manager 50m, about 600m of the 800m a 1-OCPU node can allocate. They are
Talos-managed manifests, re-applied on every Kubernetes upgrade, so they can't be lowered for
good. What is left on the two small nodes, about 400m together, can't hold every movable pod
when server-0 is drained (a Talos upgrade): some wait Pending for the few minutes server-0 is
away, and stay on the small nodes afterwards until something rebalances them. In your GitOps
repository:

- give the pods that must keep running (ingress paths, certificates, alerting) a
  PriorityClass, so they schedule first and the rest waits;
- keep requests near measured use (metrics-server, see docs/operations.md "Resource metrics");
- remember that Longhorn's CSI attacher and provisioner need two replicas each: while a volume
  is attached, Longhorn holds a minAvailable-1 PodDisruptionBudget on them, so with one
  replica the node running it can never be drained.

## Components

| Layer | Choice | Notes |
|---|---|---|
| Image | Image Factory `oracle-arm64`, extensions `iscsi-tools` and `util-linux-tools` (Longhorn) | Imported per deploy and deleted afterwards; upgrades pull the installer from the factory |
| Machine config | Rendered by the `siderolabs/talos` provider, delivered in user_data | 12-13 KB; CI checks the 32,000-byte limit |
| Bootstrap | `scripts/deploy.sh`: `talosctl bootstrap` and Argo CD's Helm chart through a Bastion port forward | Terraform needs no network path to the nodes; Talos doesn't manage Argo CD, so a Kubernetes upgrade never reverts it |
| CNI | Talos's flannel with `kubeNetworkPoliciesEnabled` (kube-network-policies, nftables) | NetworkPolicy without Cilium's memory cost (about 0.8 GiB on three nodes). It filters after kube-proxy's DNAT, as kube-router does, so policies written for k3s keep working. It fails open while its container restarts. Cilium is the fallback |
| Storage | Longhorn on the `longhorn` user volume (`/var/mnt/longhorn`), EPHEMERAL capped at `ephemeral_max_size` | Talos 1.14 mounts `/var/mnt` into the kubelet, so no kubelet extra mount is needed; Longhorn can't fill the volume etcd lives on |
| Access | Internal load balancer (6443, 50000) through OCI Bastion port forwarding | Day-to-day kubectl can go through the Tailscale operator's API-server proxy, and talosctl over each node's tailscale extension (`tailscale_auth_key`), which doesn't depend on Kubernetes |
| Upgrades | In-cluster, from GitOps: [tuppr](https://github.com/home-operations/tuppr) `TalosUpgrade` and `KubernetesUpgrade` | One node at a time, drained, in a maintenance window; minors one step at a time |
| etcd backups | [talos-backup](https://github.com/siderolabs/talos-backup) to the bucket's `etcd/` prefix | Needs the Talos API access this module grants (`os:etcd:backup`) |
| Monitoring | OCI alarms on `instance_status` and `UnhealthyBackendsPerNlb`; an APM REST monitor | Outside the cluster, free |

## Network

- VCN with a public subnet (the NLB only) and a private subnet (nodes, internal LB, Bastion
  endpoint). An empty security list replaces OCI's default one, which allows SSH from anywhere;
  network security groups do the filtering.
- The NLB preserves client IPs, so the NodePort rules allow `0.0.0.0/0`: traffic arrives from
  client addresses, not from the NLB. The nodes have no public IPs.
- Pods use 10.244.0.0/16 and services 10.96.0.0/12 (`pod_cidr`, `service_cidr`; set k3s's
  10.42.0.0/16 and 10.43.0.0/16 to reuse NetworkPolicies written for k3s). Keep the VCN outside
  both.
- Pods never reach the instance metadata service (`169.254.169.254`): a `RoutingRuleConfig`
  (`block_pod_metadata_access`) rejects traffic from `pod_cidr` to it in policy routing, before
  flannel masquerades the pod address, so it holds from a pod's first packet, unlike
  NetworkPolicies. Pods resolve through Talos's host DNS (`169.254.116.108`); the host itself
  still uses the metadata address for DNS and NTP.
