locals {
  common_tags = merge({ cluster = var.cluster_name, managed-by = "talos-oci" }, var.freeform_tags)

  node_ips = { for name, node in var.nodes : name => cidrhost(var.private_subnet_cidr, node.ip_host) }

  # The internal load balancer fronts the Kubernetes API and the Talos API of
  # every node; clients reach it through a Bastion port forward.
  lb_ip            = oci_load_balancer_load_balancer.internal.ip_address_details[0].ip_address
  cluster_endpoint = "https://${local.lb_ip}:6443"

  installer_image = data.talos_image_factory_urls.this.urls.installer

  # Each node's name on the tailnet (tailscale_auth_key), the names talosctl
  # reaches it by, and so the names its Talos API certificate must carry.
  tailscale_enabled = nonsensitive(var.tailscale_auth_key != null)
  tailscale_names   = { for name in keys(var.nodes) : name => "${var.cluster_name}-${name}" }
  tailscale_fqdns   = { for name, short in local.tailscale_names : name => var.tailscale_tailnet == null ? short : "${short}.${var.tailscale_tailnet}" }
}
