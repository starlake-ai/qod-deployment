# The control plane's identity, created before the cluster so it can hold
# Network Contributor on the node subnet first: AKS needs it on a subnet it
# does not own (the az CLI assigns it, ARM and Terraform do not).
resource "azurerm_user_assigned_identity" "control_plane" {
  name                = "${local.name}-aks"
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
}

resource "azurerm_role_assignment" "control_plane_subnet" {
  scope                = azurerm_subnet.nodes.id
  role_definition_name = "Network Contributor"
  principal_id         = azurerm_user_assigned_identity.control_plane.principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_kubernetes_cluster" "this" {
  name                = "${local.name}-aks"
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
  dns_prefix          = local.name
  kubernetes_version  = var.kubernetes_version
  sku_tier            = var.aks_sku_tier

  # Workload Identity: QoD's query pods and the collector exchange their
  # service account token for an Entra token. No secret in the cluster.
  oidc_issuer_enabled       = true
  workload_identity_enabled = true

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.control_plane.id]
  }

  api_server_access_profile {
    authorized_ip_ranges = local.api_server_cidrs
  }

  # System pool: AKS add-ons, the two managers, the collector.
  default_node_pool {
    name                        = "system"
    vm_size                     = var.system_vm_size
    node_count                  = var.system_node_count
    vnet_subnet_id              = azurerm_subnet.nodes.id
    temporary_name_for_rotation = "systemtmp"

    # One extra node during upgrades: 2 x 2 + 4 + 2 = 10 vCPU with the
    # defaults, the regional quota of a new subscription.
    upgrade_settings {
      max_surge = "1"
    }
  }

  # Azure CNI Overlay with the Cilium dataplane: pods get overlay addresses,
  # Cilium enforces the NetworkPolicies (validated live on AKS 1.36).
  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    network_data_plane  = "cilium"
    network_policy      = "cilium"
    pod_cidr            = local.pod_cidr
    service_cidr        = local.service_cidr
    dns_service_ip      = local.dns_service_ip
    load_balancer_sku   = "standard"
    outbound_type       = "loadBalancer"
  }

  depends_on = [azurerm_role_assignment.control_plane_subnet]
}

# Query pool: QoD query pods only (tainted), on an ephemeral OS disk, so
# kubelet and the pods' spill directory sit on the VM's local cache or temp
# disk instead of a remote managed disk.
resource "azurerm_kubernetes_cluster_node_pool" "query" {
  name                        = "query"
  kubernetes_cluster_id       = azurerm_kubernetes_cluster.this.id
  mode                        = "User"
  vm_size                     = var.query_vm_size
  node_count                  = var.query_node_count
  vnet_subnet_id              = azurerm_subnet.nodes.id
  os_disk_type                = "Ephemeral"
  os_disk_size_gb             = var.query_os_disk_size_gb
  kubelet_disk_type           = var.query_kubelet_disk_type
  temporary_name_for_rotation = "querytmp"
  node_labels                 = local.query_label
  node_taints                 = ["${local.query_taint.key}=${local.query_taint.value}:${local.query_taint.effect}"]

  # No surge node: one more query VM would exceed a 10 vCPU quota. The pool
  # upgrades one node at a time instead.
  upgrade_settings {
    max_unavailable = "1"
  }
}
