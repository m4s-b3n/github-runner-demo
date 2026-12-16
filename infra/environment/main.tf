data "azurerm_resource_group" "workload" {
  name = var.resource_group_name
}

data "azurerm_client_config" "deployment" {}

data "azurerm_key_vault" "bootstrap" {
  name                = var.key_vault_name
  resource_group_name = var.key_vault_resource_group
}

locals {
  tags = {
    managed_by  = "github-runner-demo"
    environment = var.environment
    lifecycle   = "nightly-disposable"
  }
}

resource "azurerm_virtual_network" "demo" {
  name                = "${var.resource_group_name}-vnet"
  location            = data.azurerm_resource_group.workload.location
  resource_group_name = data.azurerm_resource_group.workload.name
  address_space       = ["10.100.0.0/16"]
  tags                = local.tags
}

resource "azurerm_subnet" "aks" {
  name                 = "aks"
  resource_group_name  = data.azurerm_resource_group.workload.name
  virtual_network_name = azurerm_virtual_network.demo.name
  address_prefixes     = ["10.100.0.0/22"]
}

resource "azurerm_subnet" "private_endpoints" {
  name                              = "private-endpoints"
  resource_group_name               = data.azurerm_resource_group.workload.name
  virtual_network_name              = azurerm_virtual_network.demo.name
  address_prefixes                  = ["10.100.4.0/24"]
  private_endpoint_network_policies = "NetworkSecurityGroupEnabled"
}

resource "azurerm_network_security_group" "aks" {
  name                = "${var.resource_group_name}-aks-nsg"
  location            = data.azurerm_resource_group.workload.location
  resource_group_name = data.azurerm_resource_group.workload.name
  tags                = local.tags

  security_rule {
    name                       = "AllowVnetInbound"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "VirtualNetwork"
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "AllowAzureLoadBalancerInbound"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "AzureLoadBalancer"
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "DenyOtherInbound"
    priority                   = 4096
    direction                  = "Inbound"
    access                     = "Deny"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

resource "azurerm_subnet_network_security_group_association" "aks" {
  subnet_id                 = azurerm_subnet.aks.id
  network_security_group_id = azurerm_network_security_group.aks.id
}

resource "azurerm_subnet_network_security_group_association" "private_endpoints" {
  subnet_id                 = azurerm_subnet.private_endpoints.id
  network_security_group_id = azurerm_network_security_group.aks.id
}

resource "azurerm_user_assigned_identity" "aks_control_plane" {
  name                = "${var.resource_group_name}-aks-control"
  location            = data.azurerm_resource_group.workload.location
  resource_group_name = data.azurerm_resource_group.workload.name
  tags                = local.tags
}

resource "azurerm_user_assigned_identity" "arc_app" {
  name                = "${var.resource_group_name}-arc-app"
  location            = data.azurerm_resource_group.workload.location
  resource_group_name = data.azurerm_resource_group.workload.name
  tags                = local.tags
}

resource "azurerm_role_assignment" "aks_network" {
  scope                            = azurerm_subnet.aks.id
  role_definition_name             = "Network Contributor"
  principal_id                     = azurerm_user_assigned_identity.aks_control_plane.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

resource "azurerm_private_dns_zone" "vault" {
  name                = "privatelink.vaultcore.azure.net"
  resource_group_name = data.azurerm_resource_group.workload.name
  tags                = local.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "vault" {
  name                 = "${var.resource_group_name}-vault"
  private_dns_zone_id  = azurerm_private_dns_zone.vault.id
  virtual_network_id   = azurerm_virtual_network.demo.id
  registration_enabled = false
  tags                 = local.tags
}

resource "azurerm_private_endpoint" "vault" {
  name                = "${var.resource_group_name}-vault-pe"
  location            = data.azurerm_resource_group.workload.location
  resource_group_name = data.azurerm_resource_group.workload.name
  subnet_id           = azurerm_subnet.private_endpoints.id
  tags                = local.tags
  depends_on          = [azurerm_subnet_network_security_group_association.private_endpoints]

  private_service_connection {
    name                           = "${var.resource_group_name}-vault"
    private_connection_resource_id = data.azurerm_key_vault.bootstrap.id
    subresource_names              = ["vault"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "vault"
    private_dns_zone_ids = [azurerm_private_dns_zone.vault.id]
  }
}

# trivy:ignore:AVD-AZU-0040 Paid Azure Monitor ingestion is excluded; Prometheus provides metrics, not API audit logs.
# trivy:ignore:AVD-AZU-0065 Hosted CI needs the CIDR-restricted public API; private-only deployment requires another runner/network.
# trivy:ignore:AVD-AZU-0066 Tested native ValidatingAdmissionPolicies enforce workload boundaries without an additional Gatekeeper stack.
# trivy:ignore:AVD-AZU-0067 Azure-managed disk encryption is retained; customer-key recovery needs a separate persistent KMS foundation.
resource "azurerm_kubernetes_cluster" "demo" {
  # checkov:skip=CKV_AZURE_6:api_server_access_profile.authorized_ip_ranges is mandatory, validated and covered by native Terraform tests.
  # checkov:skip=CKV_AZURE_4:Paid Azure Monitor ingestion is omitted from the budget profile; in-cluster metrics are not a substitute for API audit logs.
  # checkov:skip=CKV_AZURE_115:Hosted lifecycle CI needs the restricted public API; private-only access requires a separate deployment runner/network.
  # checkov:skip=CKV_AZURE_116:Native fail-closed ValidatingAdmissionPolicies enforce the workload boundaries without an additional Gatekeeper stack.
  # checkov:skip=CKV_AZURE_117:Azure-managed disk encryption is retained; a customer-key/DES recovery foundation is not part of this disposable profile.
  # checkov:skip=CKV_AZURE_170:Paid control-plane SLA is intentionally excluded from the disposable demo budget.
  # checkov:skip=CKV_AZURE_171:Exact patch versions are preflight-checked and deployed from reviewed commits; automatic patch drift defeats reproducible measurement.
  # checkov:skip=CKV_AZURE_226:System Dsv5 nodes have no local temporary disk; the runner pool uses ephemeral OS disks.
  name                              = "${var.resource_group_name}-aks"
  location                          = data.azurerm_resource_group.workload.location
  resource_group_name               = data.azurerm_resource_group.workload.name
  dns_prefix                        = "${var.resource_group_name}-aks"
  node_resource_group               = "${var.resource_group_name}-nodes"
  kubernetes_version                = var.kubernetes_version
  sku_tier                          = "Free"
  local_account_disabled            = true
  oidc_issuer_enabled               = true
  workload_identity_enabled         = true
  role_based_access_control_enabled = true
  run_command_enabled               = false
  node_os_upgrade_channel           = "NodeImage"
  tags                              = local.tags

  lifecycle {
    precondition {
      condition     = var.kubernetes_version != null && var.operator_api_cidrs != null
      error_message = "Creating/updating AKS requires an explicit stable version and operator CIDRs."
    }
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.aks_control_plane.id]
  }

  key_vault_secrets_provider {
    secret_rotation_enabled  = true
    secret_rotation_interval = "2m"
  }

  node_provisioning_profile {
    mode               = "Manual"
    default_node_pools = "None"
  }

  azure_active_directory_role_based_access_control {
    azure_rbac_enabled = true
    tenant_id          = data.azurerm_client_config.deployment.tenant_id
  }

  api_server_access_profile {
    authorized_ip_ranges = var.operator_api_cidrs
  }

  default_node_pool {
    name                         = "system"
    vm_size                      = "Standard_D4s_v5"
    node_count                   = 2
    max_pods                     = 50
    host_encryption_enabled      = true
    os_disk_size_gb              = 128
    os_disk_type                 = "Managed"
    only_critical_addons_enabled = true
    temporary_name_for_rotation  = "systemtmp"
    zones                        = [var.availability_zone]
    vnet_subnet_id               = azurerm_subnet.aks.id
    upgrade_settings {
      max_surge = "1"
    }
  }

  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    network_data_plane  = "cilium"
    network_policy      = "cilium"
    load_balancer_sku   = "standard"
    outbound_type       = "loadBalancer"
    pod_cidr            = "10.244.0.0/16"
    service_cidr        = "10.0.0.0/16"
    dns_service_ip      = "10.0.0.10"
  }

  depends_on = [
    azurerm_role_assignment.aks_network,
    azurerm_subnet_network_security_group_association.aks
  ]
}

resource "azurerm_kubernetes_cluster_node_pool" "runners" {
  name                    = "runners"
  kubernetes_cluster_id   = azurerm_kubernetes_cluster.demo.id
  vm_size                 = var.node_vm_size
  auto_scaling_enabled    = true
  min_count               = 1
  max_count               = 2
  max_pods                = 50
  host_encryption_enabled = true
  # Image layers are unpacked into containerd's snapshot store on the OS disk;
  # a local-SSD ephemeral disk avoids the managed disk's throughput cap.
  os_disk_size_gb = 128
  os_disk_type    = "Ephemeral"
  mode            = "User"
  zones           = [var.availability_zone]
  vnet_subnet_id  = azurerm_subnet.aks.id
  node_labels     = { workload = "github-runners" }
  node_taints     = ["workload=github-runners:NoSchedule"]
  tags            = local.tags
}

resource "azurerm_federated_identity_credential" "arc_app" {
  name                      = "arc-vault-secret-sync"
  user_assigned_identity_id = azurerm_user_assigned_identity.arc_app.id
  issuer                    = azurerm_kubernetes_cluster.demo.oidc_issuer_url
  subject                   = "system:serviceaccount:arc-system:arc-vault-secret-sync"
  audience                  = ["api://AzureADTokenExchange"]
}

resource "azurerm_role_assignment" "arc_app_secrets" {
  scope                            = "${data.azurerm_key_vault.bootstrap.id}/secrets/arc-vault-client-cert"
  role_definition_name             = "Key Vault Secrets User"
  principal_id                     = azurerm_user_assigned_identity.arc_app.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}
