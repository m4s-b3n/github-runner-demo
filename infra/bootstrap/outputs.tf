output "bootstrap" {
  value = {
    prefix              = var.prefix
    subscription_id     = var.subscription_id
    tenant_id           = data.azurerm_client_config.operator.tenant_id
    resource_group_name = azurerm_resource_group.state.name
    storage_account     = azurerm_storage_account.state.name
    container           = azurerm_storage_container.bootstrap.name
    key                 = "bootstrap.tfstate"
  }
}

output "environments" {
  value = {
    for name in var.environments : name => local.github_configuration[name]
  }
}
