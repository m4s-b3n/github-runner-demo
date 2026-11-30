resource "azuread_application" "vault_reader" {
  for_each     = var.environments
  display_name = "${var.prefix}-${each.key}-arc-vault-reader"
  owners       = [data.azurerm_client_config.operator.object_id]
}

resource "azuread_service_principal" "vault_reader" {
  for_each  = var.environments
  client_id = azuread_application.vault_reader[each.key].client_id
  owners    = [data.azurerm_client_config.operator.object_id]
}

resource "azuread_application_certificate" "vault_reader" {
  for_each       = var.environments
  application_id = azuread_application.vault_reader[each.key].id
  type           = "AsymmetricX509Cert"
  encoding       = "base64"
  value          = azurerm_key_vault_certificate.vault_reader[each.key].certificate_data_base64
  end_date       = azurerm_key_vault_certificate.vault_reader[each.key].certificate_attribute[0].expires

  lifecycle {
    create_before_destroy = true
  }
}

resource "azurerm_role_assignment" "vault_reader" {
  for_each             = var.environments
  scope                = azurerm_key_vault.github[each.key].id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azuread_service_principal.vault_reader[each.key].object_id
  principal_type       = "ServicePrincipal"
}
resource "azurerm_role_assignment" "operator_certificates" {
  for_each             = var.environments
  scope                = azurerm_key_vault.github[each.key].id
  role_definition_name = "Key Vault Certificates Officer"
  principal_id         = data.azurerm_client_config.operator.object_id
}

resource "azurerm_key_vault_certificate" "vault_reader" {
  for_each     = var.environments
  name         = "arc-vault-client-cert"
  key_vault_id = azurerm_key_vault.github[each.key].id

  certificate_policy {
    issuer_parameters {
      name = "Self"
    }
    key_properties {
      exportable = true
      key_size   = 2048
      key_type   = "RSA"
      reuse_key  = false
    }
    secret_properties {
      content_type = "application/x-pem-file"
    }
    x509_certificate_properties {
      extended_key_usage = ["1.3.6.1.5.5.7.3.2"]
      key_usage          = ["digitalSignature"]
      subject            = "CN=${var.prefix}-${each.key}-arc-vault-reader"
      validity_in_months = 12
    }
    lifetime_action {
      action {
        action_type = "EmailContacts"
      }
      trigger {
        days_before_expiry = 30
      }
    }
  }

  depends_on = [azurerm_role_assignment.operator_certificates]
}
