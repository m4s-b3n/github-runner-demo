output "cluster_name" {
  value = azurerm_kubernetes_cluster.demo.name
}

output "resource_group_name" {
  value = data.azurerm_resource_group.workload.name
}

output "oidc_issuer_url" {
  value = azurerm_kubernetes_cluster.demo.oidc_issuer_url
}

output "tenant_id" {
  value = data.azurerm_client_config.deployment.tenant_id
}

output "key_vault_name" {
  value = data.azurerm_key_vault.bootstrap.name
}

output "key_vault_id" {
  value = data.azurerm_key_vault.bootstrap.id
}

output "arc_identity_client_id" {
  value = azurerm_user_assigned_identity.arc_app.client_id
}

output "platform_status" {
  value = "Flux is configured at the reviewed commit. Deploy additionally verifies cluster readiness; only the Run demo gate proves pull acceleration."
}
