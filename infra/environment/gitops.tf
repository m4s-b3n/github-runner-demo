resource "azurerm_federated_identity_credential" "arc_benchmark" {
  name                      = "arc-benchmark-vault-secret-sync"
  user_assigned_identity_id = azurerm_user_assigned_identity.arc_app.id
  issuer                    = azurerm_kubernetes_cluster.demo.oidc_issuer_url
  subject                   = "system:serviceaccount:arc-benchmark-system:arc-vault-secret-sync"
  audience                  = ["api://AzureADTokenExchange"]
}

resource "azurerm_kubernetes_cluster_extension" "flux" {
  name              = "flux"
  cluster_id        = azurerm_kubernetes_cluster.demo.id
  extension_type    = "microsoft.flux"
  release_train     = "Stable"
  release_namespace = "flux-system"

  # Azure maintains the current supported Stable extension and its controllers.
  configuration_settings = {
    "image-automation-controller.enabled" = "false"
    "image-reflector-controller.enabled"  = "false"
    "notification-controller.enabled"     = "false"
  }

  depends_on = [azurerm_kubernetes_cluster_node_pool.runners]
}

resource "azurerm_kubernetes_flux_configuration" "platform" {
  name       = "flux-system"
  cluster_id = azurerm_kubernetes_cluster.demo.id
  namespace  = "flux-system"
  scope      = "cluster"

  git_repository {
    url                      = "https://github.com/${coalesce(var.github_repository, "unset/unset")}.git"
    reference_type           = "commit"
    reference_value          = coalesce(var.git_commit, "0000000000000000000000000000000000000000")
    sync_interval_in_seconds = 60
  }

  kustomizations {
    name                       = "platform"
    path                       = "./platform/gitops"
    garbage_collection_enabled = true
    wait                       = true
    timeout_in_seconds         = 1800
    sync_interval_in_seconds   = 300
    retry_interval_in_seconds  = 60
    post_build {
      substitute = {
        TENANT_ID               = data.azurerm_client_config.deployment.tenant_id
        KEY_VAULT_NAME          = data.azurerm_key_vault.bootstrap.name
        ARC_IDENTITY_CLIENT_ID  = azurerm_user_assigned_identity.arc_app.client_id
        ARC_VAULT_CLIENT_ID     = coalesce(var.arc_vault_client_id, "unset")
        ARC_VAULT_CERT_VERSION  = coalesce(var.arc_vault_cert_version, "unset")
        ARC_GITHUB_REPOSITORY   = coalesce(var.github_repository, "unset/unset")
        ARC_WORKLOAD_SCALE_SET  = "arc-workload-${var.environment}"
        ARC_BENCHMARK_SCALE_SET = "arc-benchmark-${var.environment}"
        DEPLOYMENT_COMMIT       = coalesce(var.git_commit, "unset")
        CACHE_MAX_BYTES         = "20000000000"
        # Kustomize removes YAML quotes around placeholders before substitution.
        STRING_QUOTE         = "\""
        CACHE_RETENTION_DAYS = "30"
        CACHE_PVC_SIZE       = "32Gi"
      }
    }
  }

  lifecycle {
    precondition {
      condition = alltrue([
        var.github_repository != null, var.git_commit != null,
        var.arc_vault_client_id != null, var.arc_vault_cert_version != null
      ])
      error_message = "Deployment requires the approved repository commit and bootstrap vault-reader public identifiers."
    }
  }

  depends_on = [
    azurerm_kubernetes_cluster_extension.flux,
    azurerm_federated_identity_credential.arc_app,
    azurerm_federated_identity_credential.arc_benchmark,
    azurerm_role_assignment.arc_app_secrets,
    azurerm_private_endpoint.vault
  ]
}
