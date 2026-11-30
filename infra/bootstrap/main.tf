data "azurerm_client_config" "operator" {}

locals {
  tags = {
    managed_by = "github-runner-demo"
    repository = var.github_repository
  }
}

resource "azurerm_resource_group" "state" {
  name     = "${var.prefix}-state"
  location = var.location
  tags     = local.tags
}

resource "random_string" "suffix" {
  length  = 6
  upper   = false
  special = false
}

# trivy:ignore:AVD-AZU-0012 Hosted CI uses ephemeral public IPs; Entra-only Blob RBAC and private containers enforce access.
# trivy:ignore:AVD-AZU-0057 Retained Blob data-plane diagnostics require a paid logging destination.
# trivy:ignore:AVD-AZU-0060 Azure-managed state encryption avoids a circular recovery dependency on vaults it bootstraps.
# trivy:ignore:AVD-AZU-0061 Infrastructure encryption requires recreating the existing state account; migrate its state safely first.
resource "azurerm_storage_account" "state" {
  # checkov:skip=CKV_AZURE_33:Only Blob state/plans are used; there are no Queue workloads.
  # checkov:skip=CKV_AZURE_59:Anonymous Blob access is disabled using the current provider's allow_nested_items_to_be_public field.
  # checkov:skip=CKV2_AZURE_33:Hosted CI needs the public HTTPS endpoint; private-only CI requires an additional deployment runner/network.
  # checkov:skip=CKV2_AZURE_1:State must remain recoverable independently of the vaults it bootstraps; Azure-managed encryption avoids circular key recovery.
  name                            = "${var.prefix}tf${random_string.suffix.result}"
  resource_group_name             = azurerm_resource_group.state.name
  location                        = azurerm_resource_group.state.location
  account_tier                    = "Standard"
  account_replication_type        = "GRS"
  account_kind                    = "StorageV2"
  min_tls_version                 = "TLS1_2"
  shared_access_key_enabled       = false
  allow_nested_items_to_be_public = false
  public_network_access           = "Enabled"
  tags                            = local.tags

  blob_properties {
    versioning_enabled = true
    delete_retention_policy {
      days = 7
    }
    container_delete_retention_policy {
      days = 7
    }
  }
}

resource "azurerm_role_assignment" "operator_state" {
  scope                = azurerm_storage_account.state.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = data.azurerm_client_config.operator.object_id
}

resource "azurerm_storage_container" "bootstrap" {
  # checkov:skip=CKV2_AZURE_21:Retained Blob read diagnostics require a paid logging destination, omitted from the agreed budget profile.
  name                  = "bootstrap"
  storage_account_id    = azurerm_storage_account.state.id
  container_access_type = "private"
  depends_on            = [azurerm_role_assignment.operator_state]
}

resource "azurerm_storage_container" "environment" {
  # checkov:skip=CKV2_AZURE_21:Retained Blob read diagnostics require a paid logging destination, omitted from the agreed budget profile.
  for_each              = var.environments
  name                  = each.key
  storage_account_id    = azurerm_storage_account.state.id
  container_access_type = "private"
  depends_on            = [azurerm_role_assignment.operator_state]
}

resource "azurerm_storage_container" "plans" {
  # checkov:skip=CKV2_AZURE_21:Retained Blob read diagnostics require a paid logging destination, omitted from the agreed budget profile.
  for_each              = var.environments
  name                  = "${each.key}-plans"
  storage_account_id    = azurerm_storage_account.state.id
  container_access_type = "private"
  depends_on            = [azurerm_role_assignment.operator_state]
}

resource "azurerm_storage_management_policy" "plans" {
  storage_account_id = azurerm_storage_account.state.id
  dynamic "rule" {
    for_each = var.environments
    content {
      name    = "${rule.value}-plan-expiry"
      enabled = true
      filters {
        prefix_match = ["${rule.value}-plans/"]
        blob_types   = ["blockBlob"]
      }
      actions {
        base_blob {
          delete_after_days_since_modification_greater_than = 1
        }
        version {
          delete_after_days_since_creation = 1
        }
      }
    }
  }
}

resource "azurerm_storage_blob" "lifecycle_lock" {
  for_each             = var.environments
  name                 = "lifecycle.lock"
  storage_container_id = azurerm_storage_container.environment[each.key].id
  type                 = "Block"
  source_content       = "Lifecycle coordination; do not delete or overwrite."
}

resource "azurerm_resource_group" "environment" {
  for_each = var.environments
  name     = "${var.prefix}-${each.key}"
  location = var.location
  tags     = merge(local.tags, { environment = each.key })
}

resource "azuread_application" "deploy" {
  for_each     = var.environments
  display_name = "${var.prefix}-${each.key}-github-deploy"
  owners       = [data.azurerm_client_config.operator.object_id]
}

resource "azuread_service_principal" "deploy" {
  for_each  = var.environments
  client_id = azuread_application.deploy[each.key].client_id
  owners    = [data.azurerm_client_config.operator.object_id]
}

resource "azuread_application_federated_identity_credential" "github" {
  # checkov:skip=CKV_AZURE_249:Exact repo/environment subjects are protected by tested main-only GitHub deployment policies; no wildcard subject is trusted.
  for_each       = var.environments
  application_id = azuread_application.deploy[each.key].id
  display_name   = "github-environment"
  audiences      = ["api://AzureADTokenExchange"]
  issuer         = "https://token.actions.githubusercontent.com"
  subject        = "${var.github_oidc_subject_prefix}:environment:${each.key}"
}

resource "azurerm_role_assignment" "deploy_resources" {
  for_each             = var.environments
  scope                = azurerm_resource_group.environment[each.value].id
  role_definition_name = "Contributor"
  principal_id         = azuread_service_principal.deploy[each.key].object_id
}

resource "azurerm_role_assignment" "cluster_admin" {
  for_each             = var.environments
  scope                = azurerm_resource_group.environment[each.value].id
  role_definition_name = "Azure Kubernetes Service RBAC Cluster Admin"
  principal_id         = azuread_service_principal.deploy[each.key].object_id
}

resource "azurerm_role_definition" "regional_read" {
  name        = "${var.prefix}-aks-regional-read"
  scope       = "/subscriptions/${var.subscription_id}"
  description = "Only regional AKS version, VM SKU and quota preflight reads."
  permissions {
    actions = [
      "Microsoft.ContainerService/locations/*/read",
      "Microsoft.Compute/skus/read",
      "Microsoft.Compute/locations/usages/read",
    ]
  }
  assignable_scopes = ["/subscriptions/${var.subscription_id}"]
}

resource "azurerm_role_assignment" "regional_read" {
  for_each           = var.environments
  scope              = "/subscriptions/${var.subscription_id}"
  role_definition_id = azurerm_role_definition.regional_read.role_definition_resource_id
  principal_id       = azuread_service_principal.deploy[each.key].object_id
}

resource "azurerm_role_assignment" "plans" {
  for_each             = var.environments
  scope                = "${azurerm_storage_account.state.id}/blobServices/default/containers/${azurerm_storage_container.plans[each.value].name}"
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azuread_service_principal.deploy[each.key].object_id
}

resource "azurerm_role_assignment" "deploy_state" {
  for_each             = var.environments
  scope                = "${azurerm_storage_account.state.id}/blobServices/default/containers/${azurerm_storage_container.environment[each.value].name}"
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azuread_service_principal.deploy[each.key].object_id
}

resource "azurerm_role_assignment" "deploy_state_metadata" {
  for_each             = var.environments
  scope                = azurerm_storage_account.state.id
  role_definition_name = "Reader"
  principal_id         = azuread_service_principal.deploy[each.key].object_id
}
