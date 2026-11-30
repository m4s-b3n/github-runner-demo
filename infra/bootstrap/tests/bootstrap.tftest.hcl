mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = {
      object_id = "00000000-0000-0000-0000-000000000002"
      tenant_id = "00000000-0000-0000-0000-000000000003"
    }
  }
  mock_data "azurerm_kubernetes_service_versions" {
    defaults = {
      latest_version = "1.37.2"
    }
  }
  mock_resource "azurerm_resource_group" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/mock"
    }
  }
  mock_resource "azurerm_storage_account" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/mock/providers/Microsoft.Storage/storageAccounts/mockaccount"
    }
  }
  mock_resource "azurerm_key_vault" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/mock/providers/Microsoft.KeyVault/vaults/mockvault"
    }
  }
  mock_resource "azurerm_key_vault_certificate" {
    defaults = {
      certificate_data_base64 = "cHVibGlj"
      secret_id               = "https://mockvault.vault.azure.net/secrets/arc-vault-client-cert/0123456789abcdef0123456789abcdef"
      certificate_attribute = [{
        created        = "2026-01-01T00:00:00Z"
        enabled        = true
        expires        = "2027-01-01T00:00:00Z"
        not_before     = "2026-01-01T00:00:00Z"
        recovery_level = "Recoverable"
        updated        = "2026-01-01T00:00:00Z"
      }]
    }
  }
}
mock_provider "azuread" {
  mock_resource "azuread_application" {
    defaults = {
      client_id = "00000000-0000-0000-0000-000000000004"
      id        = "/applications/00000000-0000-0000-0000-000000000004"
    }
  }
  mock_resource "azuread_service_principal" {
    defaults = {
      object_id = "00000000-0000-0000-0000-000000000005"
    }
  }
}
mock_provider "random" {
  mock_resource "random_string" {
    defaults = {
      result = "abc123"
    }
  }
}
mock_provider "github" {}

variables {
  subscription_id            = "00000000-0000-0000-0000-000000000001"
  prefix                     = "testarc"
  github_repository          = "example/runner-demo"
  github_oidc_subject_prefix = "repo:example@123/runner-demo@456"
  environments               = ["demo", "production"]
  operator_api_cidrs         = ["203.0.113.1/32"]
}

run "reject_unsupported_baseline" {
  command = plan
  variables {
    baseline_cost_acknowledgement = ""
  }
  expect_failures = [var.baseline_cost_acknowledgement]
}

run "scoped_trust_and_state" {
  command = apply

  assert {
    condition = (
      length(github_repository_environment.workload) == length(var.environments) &&
      length(azuread_application.deploy) == length(var.environments) &&
      length(azuread_application_federated_identity_credential.github) == length(var.environments)
    )
    error_message = "Every workload must have exactly one GitHub environment and federated deployment identity."
  }
  assert {
    condition = alltrue([
      for name in var.environments :
      github_repository_environment.workload[name].deployment_branch_policy[0].custom_branch_policies &&
      !github_repository_environment.workload[name].deployment_branch_policy[0].protected_branches &&
      github_repository_environment_deployment_policy.main[name].branch_pattern == "main" &&
      !github_repository_environment.workload[name].can_admins_bypass &&
      length(github_repository_environment.workload[name].reviewers) == 0
    ])
    error_message = "Each workload must have one main-only GitHub environment and identity, with no approval gate for any operation."
  }
  assert {
    condition = (
      github_actions_variable.nightly_teardown.value == "true" &&
      toset(jsondecode(github_actions_variable.environments.value)) == var.environments &&
      alltrue([
        for name in var.environments :
        github_actions_environment_variable.configuration["${name}/AZURE_CLIENT_ID"].value == azuread_application.deploy[name].client_id &&
        github_actions_environment_variable.configuration["${name}/AKS_KUBERNETES_VERSION"].value == data.azurerm_kubernetes_service_versions.available.latest_version &&
        github_actions_environment_variable.configuration["${name}/OPERATOR_API_CIDRS"].value == jsonencode(var.operator_api_cidrs) &&
        github_actions_environment_variable.configuration["${name}/ARC_VAULT_CERT_VERSION"].value == "0123456789abcdef0123456789abcdef" &&
        github_actions_environment_variable.configuration["${name}/TF_STATE_GROUP"].value == azurerm_resource_group.state.name
        && github_actions_environment_variable.configuration["${name}/TF_STATE_CONTAINER"].value == name
        && github_actions_environment_variable.configuration["${name}/TF_PLAN_CONTAINER"].value == "${name}-plans"
      ])
    )
    error_message = "Bootstrap must publish every nightly cleanup target and configure its identity, state/plan containers, region version and pinned certificate without manual variable import."
  }

  assert {
    condition = alltrue([
      for name in var.environments :
      azurerm_role_assignment.vault_reader[name].scope == azurerm_key_vault.github[name].id &&
      azurerm_role_assignment.vault_reader[name].principal_id == azuread_service_principal.vault_reader[name].object_id &&
      azurerm_role_assignment.vault_reader[name].role_definition_name == "Key Vault Secrets User" &&
      azuread_application_certificate.vault_reader[name].value == azurerm_key_vault_certificate.vault_reader[name].certificate_data_base64 &&
      azuread_application_certificate.vault_reader[name].encoding == "base64" &&
      azurerm_key_vault_certificate.vault_reader[name].certificate_policy[0].secret_properties[0].content_type == "application/x-pem-file"
    ])
    error_message = "The vault-reader identity must use only a public certificate and have vault-scoped read access."
  }

  assert {
    condition = alltrue([
      for name in var.environments :
      azurerm_role_assignment.deploy_resources[name].role_definition_name == "Contributor" &&
      azurerm_role_assignment.deploy_state[name].role_definition_name == "Storage Blob Data Contributor" &&
      azurerm_role_assignment.plans[name].role_definition_name == "Storage Blob Data Contributor" &&
      azurerm_role_assignment.regional_read[name].principal_id == azuread_service_principal.deploy[name].object_id &&
      azurerm_role_assignment.cluster_admin[name].scope == azurerm_resource_group.environment[name].id
    ])
    error_message = "The shared lifecycle identity must support preview, saved-plan storage, deployment and teardown within the workload scope."
  }
  assert {
    condition = alltrue([
      for name in var.environments :
      azuread_application_federated_identity_credential.github[name].subject ==
      "repo:example@123/runner-demo@456:environment:${name}"
    ])
    error_message = "Federation must bind an exact repository and environment."
  }

  assert {
    condition = alltrue([
      for name in var.environments :
      azurerm_role_assignment.deploy_resources[name].scope == azurerm_resource_group.environment[name].id &&
      azurerm_role_assignment.deploy_state[name].scope ==
      "${azurerm_storage_account.state.id}/blobServices/default/containers/${name}"
    ])
    error_message = "Deployment access must stay in its own resource group/state container."
  }
  assert {
    condition = (
      !azurerm_storage_account.state.shared_access_key_enabled &&
      !azurerm_storage_account.state.allow_nested_items_to_be_public &&
      azurerm_storage_account.state.blob_properties[0].versioning_enabled &&
      alltrue([for container in azurerm_storage_container.environment :
      container.container_access_type == "private"])
    )
    error_message = "State must use private blobs, Entra authentication and recovery."
  }
  assert {
    condition = (
      alltrue([for vault in azurerm_key_vault.github :
        vault.rbac_authorization_enabled && vault.purge_protection_enabled &&
        vault.network_acls[0].default_action == "Deny" &&
        vault.network_acls[0].bypass == "None" &&
        toset(vault.network_acls[0].ip_rules) == toset(var.operator_api_cidrs)
      ]) &&
      alltrue([for assignment in azurerm_role_assignment.vault_delegation :
        assignment.condition_version == "2.0" &&
        strcontains(assignment.condition, "4633458b-17de-408a-b874-0445c86b69e6") &&
        strcontains(assignment.condition, "ServicePrincipal")
      ]) &&
      alltrue([for name in var.environments :
        azurerm_role_assignment.vault_delegation[name].scope == azurerm_key_vault.github[name].id &&
        azurerm_role_assignment.network_delegation[name].scope == azurerm_resource_group.environment[name].id
      ])
    )
    error_message = "Vault data access must be firewalled/RBAC-protected and delegation must stay in the workload/vault scopes."
  }
}

run "refresh_vault_ip_only" {
  command = plan

  variables {
    operator_api_cidrs = ["203.0.113.2/32"]
  }

  plan_options {
    target = [azurerm_key_vault.github]
  }

  assert {
    condition = alltrue([
      for name in var.environments :
      toset(azurerm_key_vault.github[name].network_acls[0].ip_rules) == toset(["203.0.113.2/32"])
    ])
    error_message = "The targeted vault plan must update every environment's operator IP."
  }
}

run "legacy_subject" {
  command = plan
  variables {
    github_oidc_subject_prefix = "repo:example/runner-demo"
  }
  assert {
    condition     = azuread_application_federated_identity_credential.github["demo"].subject == "repo:example/runner-demo:environment:demo"
    error_message = "Repositories using legacy subjects must retain their exact name-based trust."
  }
}

run "reject_wildcard_subject" {
  command = plan
  variables {
    github_oidc_subject_prefix = "repo:example/*"
  }
  expect_failures = [var.github_oidc_subject_prefix]
}

run "reject_wildcard_environment" {
  command = plan
  variables {
    environments = ["*"]
  }
  expect_failures = [var.environments]
}

run "reject_reserved_environment" {
  command = plan
  variables {
    environments = ["bootstrap", "demo-plans"]
  }
  expect_failures = [var.environments]
}
