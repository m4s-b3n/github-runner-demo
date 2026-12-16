mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id = "00000000-0000-0000-0000-000000000001"
    }
  }
  mock_data "azurerm_resource_group" {
    defaults = {
      name     = "test-demo"
      location = "westeurope"
      id       = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test-demo"
    }
  }
  mock_data "azurerm_key_vault" {
    defaults = {
      id                  = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test-state/providers/Microsoft.KeyVault/vaults/test-vault"
      name                = "test-vault"
      tenant_id           = "00000000-0000-0000-0000-000000000001"
      resource_group_name = "test-state"
    }
  }
  mock_resource "azurerm_kubernetes_cluster" {
    defaults = {
      id              = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test-demo/providers/Microsoft.ContainerService/managedClusters/test-demo-aks"
      oidc_issuer_url = "https://eastus.oic.prod-aks.azure.com/00000000-0000-0000-0000-000000000001/"
    }
  }
  mock_resource "azurerm_virtual_network" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test-demo/providers/Microsoft.Network/virtualNetworks/test-vnet"
    }
  }
  mock_resource "azurerm_network_security_group" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test-demo/providers/Microsoft.Network/networkSecurityGroups/test-aks"
    }
  }
  mock_resource "azurerm_subnet" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test-demo/providers/Microsoft.Network/virtualNetworks/test-vnet/subnets/aks"
    }
  }
  mock_resource "azurerm_private_dns_zone" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test-demo/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net"
    }
  }
  mock_resource "azurerm_private_dns_zone_virtual_network_link" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test-demo/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net/virtualNetworkLinks/test-link"
    }
  }
  mock_resource "azurerm_private_endpoint" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test-demo/providers/Microsoft.Network/privateEndpoints/test-vault-pe"
    }
  }
  mock_resource "azurerm_user_assigned_identity" {
    defaults = {
      id           = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test-demo/providers/Microsoft.ManagedIdentity/userAssignedIdentities/test-identity"
      client_id    = "00000000-0000-0000-0000-000000000002"
      principal_id = "00000000-0000-0000-0000-000000000003"
    }
  }
  mock_resource "azurerm_role_assignment" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test-demo/providers/Microsoft.Authorization/roleAssignments/00000000-0000-0000-0000-000000000004"
    }
  }
  mock_resource "azurerm_federated_identity_credential" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/test-demo/providers/Microsoft.ManagedIdentity/userAssignedIdentities/test-identity/federatedIdentityCredentials/arc-app-secret-sync"
    }
  }
}

variables {
  subscription_id          = "00000000-0000-0000-0000-000000000001"
  resource_group_name      = "test-demo"
  key_vault_name           = "test-vault"
  key_vault_resource_group = "test-state"
  operator_api_cidrs       = ["203.0.113.1/32"]
  kubernetes_version       = "1.37.1"
  github_repository        = "example/runner-demo"
  arc_vault_client_id      = "00000000-0000-0000-0000-000000000004"
  arc_vault_cert_version   = "0123456789abcdef0123456789abcdef"
}

run "secure_bounded_foundation" {
  command = apply
  assert {
    condition = (
      azurerm_kubernetes_cluster.demo.local_account_disabled &&
      !azurerm_kubernetes_cluster.demo.run_command_enabled &&
      azurerm_kubernetes_cluster.demo.role_based_access_control_enabled &&
      azurerm_kubernetes_cluster.demo.workload_identity_enabled &&
      azurerm_kubernetes_cluster.demo.oidc_issuer_enabled &&
      azurerm_kubernetes_cluster.demo.network_profile[0].network_policy == "cilium" &&
      azurerm_kubernetes_cluster.demo.azure_active_directory_role_based_access_control[0].azure_rbac_enabled &&
      azurerm_kubernetes_cluster.demo.identity[0].type == "UserAssigned" &&
      toset(azurerm_kubernetes_cluster.demo.identity[0].identity_ids) ==
      toset([azurerm_user_assigned_identity.aks_control_plane.id]) &&
      toset(azurerm_kubernetes_cluster.demo.api_server_access_profile[0].authorized_ip_ranges) == toset(var.operator_api_cidrs)
    )
    error_message = "AKS must use Entra/RBAC/workload identity and explicit operator API restrictions."
  }
  assert {
    condition = (
      azurerm_kubernetes_cluster.demo.default_node_pool[0].node_count == 2 &&
      azurerm_kubernetes_cluster.demo.default_node_pool[0].vm_size == "Standard_D4s_v5" &&
      azurerm_kubernetes_cluster.demo.default_node_pool[0].max_pods == 50 &&
      azurerm_kubernetes_cluster.demo.default_node_pool[0].host_encryption_enabled &&
      toset(azurerm_kubernetes_cluster.demo.default_node_pool[0].zones) == toset(["2"]) &&
      azurerm_kubernetes_cluster_node_pool.runners.auto_scaling_enabled &&
      azurerm_kubernetes_cluster_node_pool.runners.min_count == 1 &&
      azurerm_kubernetes_cluster_node_pool.runners.max_count == 2 &&
      azurerm_kubernetes_cluster_node_pool.runners.max_pods == 50 &&
      azurerm_kubernetes_cluster_node_pool.runners.host_encryption_enabled &&
      azurerm_kubernetes_cluster_node_pool.runners.vm_size == "Standard_D4ds_v5" &&
      azurerm_kubernetes_cluster_node_pool.runners.os_disk_type == "Ephemeral" &&
      toset(azurerm_kubernetes_cluster_node_pool.runners.zones) == toset(["2"])
    )
    error_message = "Keep the supported system minimum and bounded runner pool with one cache-bootstrap node."
  }
  assert {
    condition = (
      toset(azurerm_virtual_network.demo.address_space) == toset(["10.100.0.0/16"]) &&
      toset(azurerm_subnet.aks.address_prefixes) == toset(["10.100.0.0/22"]) &&
      azurerm_subnet_network_security_group_association.aks.subnet_id == azurerm_subnet.aks.id &&
      azurerm_subnet_network_security_group_association.aks.network_security_group_id == azurerm_network_security_group.aks.id &&
      alltrue([
        for rule in azurerm_network_security_group.aks.security_rule :
        rule.direction == "Inbound"
      ]) &&
      toset([for rule in azurerm_network_security_group.aks.security_rule : "${rule.source_address_prefix}:${rule.access}"]) ==
      toset(["VirtualNetwork:Allow", "AzureLoadBalancer:Allow", "*:Deny"]) &&
      toset(azurerm_subnet.private_endpoints.address_prefixes) == toset(["10.100.4.0/24"]) &&
      azurerm_subnet.private_endpoints.private_endpoint_network_policies == "NetworkSecurityGroupEnabled" &&
      azurerm_subnet_network_security_group_association.private_endpoints.subnet_id == azurerm_subnet.private_endpoints.id &&
      azurerm_subnet_network_security_group_association.private_endpoints.network_security_group_id == azurerm_network_security_group.aks.id &&
      azurerm_kubernetes_cluster.demo.default_node_pool[0].vnet_subnet_id == azurerm_subnet.aks.id &&
      azurerm_kubernetes_cluster_node_pool.runners.vnet_subnet_id == azurerm_subnet.aks.id &&
      azurerm_private_endpoint.vault.private_service_connection[0].private_connection_resource_id == data.azurerm_key_vault.bootstrap.id &&
      azurerm_private_dns_zone_virtual_network_link.vault.virtual_network_id == azurerm_virtual_network.demo.id &&
      azurerm_role_assignment.aks_network.role_definition_name == "Network Contributor" &&
      azurerm_role_assignment.aks_network.scope == azurerm_subnet.aks.id &&
      azurerm_role_assignment.arc_app_secrets.scope == "${data.azurerm_key_vault.bootstrap.id}/secrets/arc-vault-client-cert" &&
      azurerm_role_assignment.arc_app_secrets.role_definition_name == "Key Vault Secrets User" &&
      data.azurerm_key_vault.bootstrap.name == var.key_vault_name &&
      azurerm_federated_identity_credential.arc_app.subject == "system:serviceaccount:arc-system:arc-vault-secret-sync" &&
      azurerm_federated_identity_credential.arc_benchmark.subject == "system:serviceaccount:arc-benchmark-system:arc-vault-secret-sync" &&
      azurerm_federated_identity_credential.arc_benchmark.user_assigned_identity_id == azurerm_user_assigned_identity.arc_app.id
    )
    error_message = "Use an AKS VNet with private Key Vault connectivity and scope identity permissions narrowly."
  }
  assert {
    condition = (
      data.azurerm_key_vault.bootstrap.resource_group_name == var.key_vault_resource_group &&
      azurerm_kubernetes_cluster.demo.key_vault_secrets_provider[0].secret_rotation_enabled
    )
    error_message = "Use the pre-existing bootstrap Key Vault and enable workload secret rotation."
  }
}

run "non_demo_environment_routing" {
  command = plan
  variables {
    environment = "review-01"
  }
  assert {
    condition = (
      one(azurerm_kubernetes_flux_configuration.platform.kustomizations).post_build[0].substitute.ARC_WORKLOAD_SCALE_SET == "arc-workload-review-01" &&
      one(azurerm_kubernetes_flux_configuration.platform.kustomizations).post_build[0].substitute.ARC_BENCHMARK_SCALE_SET == "arc-benchmark-review-01" &&
      azurerm_kubernetes_cluster.demo.tags.environment == "review-01"
    )
    error_message = "A non-demo environment must have its own workload and benchmark runner targets and resource tags."
  }
}

run "reject_bootstrap_as_workload" {
  command = plan
  variables {
    environment = "bootstrap"
  }
  expect_failures = [var.environment]
}

run "reject_unrestricted_api" {
  command = plan
  variables {
    operator_api_cidrs = ["0.0.0.0/0"]
  }
  expect_failures = [var.operator_api_cidrs]
}

run "main_branch_gitops" {
  command = plan
  assert {
    condition = (
      azurerm_kubernetes_cluster_extension.flux.extension_type == "microsoft.flux" &&
      azurerm_kubernetes_cluster_extension.flux.release_train == "Stable" &&
      azurerm_kubernetes_flux_configuration.platform.git_repository[0].reference_type == "branch" &&
      azurerm_kubernetes_flux_configuration.platform.git_repository[0].reference_value == "main" &&
      azurerm_kubernetes_flux_configuration.platform.git_repository[0].url == "https://github.com/${var.github_repository}.git" &&
      azurerm_kubernetes_flux_configuration.platform.git_repository[0].https_key_base64 == null &&
      one(azurerm_kubernetes_flux_configuration.platform.kustomizations).garbage_collection_enabled &&
      one(azurerm_kubernetes_flux_configuration.platform.kustomizations).post_build[0].substitute.ARC_VAULT_CERT_VERSION == var.arc_vault_cert_version &&
      !contains(keys(one(azurerm_kubernetes_flux_configuration.platform.kustomizations).post_build[0].substitute), "DEPLOYMENT_COMMIT")
    )
    error_message = "Flux must follow main, use no Git credentials and prune managed resources."
  }
}

run "reject_missing_gitops_identity" {
  command = plan
  variables {
    arc_vault_client_id = null
  }
  expect_failures = [azurerm_kubernetes_flux_configuration.platform]
}

run "require_explicit_deploy_inputs" {
  command = plan
  variables {
    operator_api_cidrs = null
    kubernetes_version = null
  }
  expect_failures = [azurerm_kubernetes_cluster.demo]
}

run "reject_runner_size_without_local_disk" {
  command = plan
  variables {
    node_vm_size = "Standard_D2s_v5"
  }
  expect_failures = [var.node_vm_size]
}

run "require_admission_policy_support" {
  command = plan
  variables {
    kubernetes_version = "1.29.99"
  }
  expect_failures = [var.kubernetes_version]
}
