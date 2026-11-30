resource "azurerm_key_vault" "github" {
  # checkov:skip=CKV_AZURE_189:Initial operator imports need HTTPS access; default-deny /24-or-narrower operator ACLs and Entra RBAC restrict it.
  # checkov:skip=CKV2_AZURE_32:The workload module creates this vault's private endpoint and private DNS; bootstrap must precede that network.
  for_each                      = var.environments
  name                          = "${var.prefix}${substr(sha256(each.key), 0, 3)}${random_string.suffix.result}kv"
  resource_group_name           = azurerm_resource_group.state.name
  location                      = azurerm_resource_group.state.location
  tenant_id                     = data.azurerm_client_config.operator.tenant_id
  sku_name                      = "standard"
  rbac_authorization_enabled    = true
  public_network_access_enabled = true
  purge_protection_enabled      = true
  soft_delete_retention_days    = 7
  tags                          = merge(local.tags, { environment = each.key })
  network_acls {
    default_action = "Deny"
    bypass         = "None"
    ip_rules       = var.operator_api_cidrs
  }
}

resource "azurerm_role_assignment" "operator_secrets" {
  for_each             = var.environments
  scope                = azurerm_key_vault.github[each.key].id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.operator.object_id
}

resource "azurerm_role_definition" "vault_network" {
  name        = "${var.prefix}-vault-private-endpoint"
  scope       = azurerm_resource_group.state.id
  description = "Read vault configuration and approve only its private endpoints."
  permissions {
    actions = [
      "Microsoft.KeyVault/vaults/read",
      "Microsoft.KeyVault/vaults/privateEndpointConnections/read",
      "Microsoft.KeyVault/vaults/privateEndpointConnectionsApproval/action",
    ]
  }
  assignable_scopes = [azurerm_resource_group.state.id]
}

resource "azurerm_role_assignment" "vault_metadata" {
  for_each             = var.environments
  scope                = azurerm_key_vault.github[each.value].id
  role_definition_name = "Reader"
  principal_id         = azuread_service_principal.deploy[each.key].object_id
}

resource "azurerm_role_assignment" "vault_network" {
  for_each           = var.environments
  scope              = azurerm_key_vault.github[each.value].id
  role_definition_id = azurerm_role_definition.vault_network.role_definition_resource_id
  principal_id       = azuread_service_principal.deploy[each.key].object_id
}

resource "azurerm_role_assignment" "vault_delegation" {
  for_each             = var.environments
  scope                = azurerm_key_vault.github[each.value].id
  role_definition_name = "Role Based Access Control Administrator"
  principal_id         = azuread_service_principal.deploy[each.key].object_id
  condition_version    = "2.0"
  # Delegation cannot grant Owner, another administrator, or secret-write access.
  # PrincipalType must also be explicit on the workload's managed-identity grant.
  condition = <<-CONDITION
    (
      !(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})
      OR (
        @Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {4633458b-17de-408a-b874-0445c86b69e6}
        AND @Request[Microsoft.Authorization/roleAssignments:PrincipalType] ForAnyOfAnyValues:StringEqualsIgnoreCase {'ServicePrincipal'}
      )
    )
    AND (
      !(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})
      OR (
        @Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {4633458b-17de-408a-b874-0445c86b69e6}
        AND @Resource[Microsoft.Authorization/roleAssignments:PrincipalType] ForAnyOfAnyValues:StringEqualsIgnoreCase {'ServicePrincipal'}
      )
    )
  CONDITION
}
