data "azurerm_kubernetes_service_versions" "available" {
  location        = var.location
  include_preview = false
}

locals {
  repository_name = split("/", var.github_repository)[1]
  github_configuration = {
    for name in var.environments : name => {
      AZURE_CLIENT_ID           = azuread_application.deploy[name].client_id
      AZURE_TENANT_ID           = data.azurerm_client_config.operator.tenant_id
      AZURE_SUBSCRIPTION_ID     = var.subscription_id
      AZURE_RESOURCE_GROUP      = azurerm_resource_group.environment[name].name
      AZURE_KEY_VAULT_NAME      = azurerm_key_vault.github[name].name
      TF_STATE_ACCOUNT          = azurerm_storage_account.state.name
      TF_STATE_CONTAINER        = azurerm_storage_container.environment[name].name
      TF_STATE_GROUP            = azurerm_resource_group.state.name
      TF_PLAN_CONTAINER         = azurerm_storage_container.plans[name].name
      AKS_KUBERNETES_VERSION    = data.azurerm_kubernetes_service_versions.available.latest_version
      ARC_VAULT_CLIENT_ID       = azuread_application.vault_reader[name].client_id
      ARC_VAULT_CERT_VERSION    = element(reverse(split("/", azurerm_key_vault_certificate.vault_reader[name].secret_id)), 0)
      OPERATOR_API_CIDRS        = jsonencode(var.operator_api_cidrs)
      ACKNOWLEDGE_BASELINE_COST = var.baseline_cost_acknowledgement
    }
  }
  github_variables = merge([
    for environment, variables in local.github_configuration : {
      for name, value in variables : "${environment}/${name}" => {
        environment = environment
        name        = name
        value       = value
      }
    }
  ]...)
}

resource "github_repository_environment" "workload" {
  for_each          = var.environments
  repository        = local.repository_name
  environment       = each.key
  can_admins_bypass = false

  deployment_branch_policy {
    protected_branches     = false
    custom_branch_policies = true
  }
}

resource "github_repository_environment_deployment_policy" "main" {
  for_each       = var.environments
  repository     = local.repository_name
  environment    = github_repository_environment.workload[each.key].environment
  branch_pattern = "main"
}

resource "github_actions_environment_variable" "configuration" {
  for_each      = local.github_variables
  repository    = local.repository_name
  environment   = github_repository_environment.workload[each.value.environment].environment
  variable_name = each.value.name
  value         = each.value.value
}

resource "github_actions_variable" "nightly_teardown" {
  repository    = local.repository_name
  variable_name = "SCHEDULED_TEARDOWN_ENABLED"
  value         = "true"
}

resource "github_actions_variable" "environments" {
  repository    = local.repository_name
  variable_name = "WORKLOAD_ENVIRONMENTS"
  value         = jsonencode(sort(tolist(var.environments)))
}

variable "baseline_cost_acknowledgement" {
  type        = string
  default     = "2xD4s_v5+1-2xD4ds_v5"
  description = "Accepted baseline VM footprint; defaults to the documented bounded demo profile."
  validation {
    condition     = var.baseline_cost_acknowledgement == "2xD4s_v5+1-2xD4ds_v5"
    error_message = "The supported demo baseline is \"2xD4s_v5+1-2xD4ds_v5\"; review its VM, disk and private endpoint costs."
  }
}
