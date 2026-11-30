variable "subscription_id" {
  type = string
}

variable "resource_group_name" {
  type        = string
  description = "Existing workload group owned by bootstrap; never the state resource group."
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,62}$", var.resource_group_name))
    error_message = "Use the bootstrap workload resource-group name."
  }
}

variable "key_vault_name" {
  type        = string
  description = "Existing RBAC-enabled bootstrap Key Vault that stores the GitHub App secrets."
  validation {
    condition     = can(regex("^[A-Za-z][A-Za-z0-9-]{1,22}[A-Za-z0-9]$", var.key_vault_name))
    error_message = "Use the existing 3-24 character Azure Key Vault name from bootstrap outputs."
  }
}

variable "key_vault_resource_group" {
  type        = string
  description = "Bootstrap state resource group that owns the existing Key Vault."
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,62}$", var.key_vault_resource_group))
    error_message = "Use the bootstrap state resource-group name."
  }
}

variable "environment" {
  type    = string
  default = "demo"
  validation {
    condition = (
      can(regex("^[a-z][a-z0-9-]{1,18}[a-z0-9]$", var.environment)) &&
      !strcontains(var.environment, "--") && var.environment != "bootstrap" &&
      !endswith(var.environment, "-plans")
    )
    error_message = "Use a bootstrap-managed environment: 3-20 lowercase letters/digits/hyphens, no trailing/doubled hyphens; bootstrap and the -plans suffix are reserved."
  }
}

variable "operator_api_cidrs" {
  type        = list(string)
  default     = null
  description = "Explicit operator IPv4 public egress ranges, /24 or narrower."
  validation {
    condition = var.operator_api_cidrs == null ? true : length(var.operator_api_cidrs) > 0 && alltrue([
      for cidr in var.operator_api_cidrs :
      can(cidrnetmask(cidr)) && try(tonumber(split("/", cidr)[1]) >= 24, false)
    ])
    error_message = "Supply at least one valid IPv4 CIDR /24 or narrower; no unrestricted API access."
  }
}

variable "kubernetes_version" {
  type        = string
  default     = null
  description = "Explicit currently supported AKS patch version, checked against the regional API before deploy."
  validation {
    condition = var.kubernetes_version == null ? true : (
      can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.kubernetes_version)) &&
      try(
        tonumber(split(".", var.kubernetes_version)[0]) > 1 ||
        (tonumber(split(".", var.kubernetes_version)[0]) == 1 && tonumber(split(".", var.kubernetes_version)[1]) >= 30),
        false
      )
    )
    error_message = "Use an explicit supported AKS patch version at least 1.30 for ValidatingAdmissionPolicy."
  }
}

variable "node_vm_size" {
  type        = string
  default     = "Standard_D2s_v5"
  description = "Small 2-vCPU demo nodes; verify regional SKU/quota before deployment."
}

variable "availability_zone" {
  type        = string
  default     = "2"
  description = "Single explicitly selected availability zone with confirmed subscription quota."
  validation {
    condition     = contains(["1", "2", "3"], var.availability_zone)
    error_message = "Use an available numbered Azure availability zone: 1, 2, or 3."
  }
}

variable "github_repository" {
  type        = string
  default     = null
  description = "Public owner/repository used by Flux; no Git credentials enter Terraform."
  validation {
    condition     = var.github_repository == null ? true : can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "Use an owner/repository name."
  }
}

variable "git_commit" {
  type        = string
  default     = null
  description = "Immutable GitHub deployment commit, bound to the reviewed saved plan."
  validation {
    condition     = var.git_commit == null ? true : can(regex("^[0-9a-f]{40}$", var.git_commit))
    error_message = "Use the full lowercase deployment commit SHA."
  }
}

variable "arc_vault_client_id" {
  type        = string
  default     = null
  description = "Public Entra application client ID from bootstrap, not a credential."
  validation {
    condition     = var.arc_vault_client_id == null ? true : can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", var.arc_vault_client_id))
    error_message = "Use the bootstrap vault-reader application client ID."
  }
}

variable "arc_vault_cert_version" {
  type        = string
  default     = null
  description = "Pinned Key Vault certificate version from bootstrap, not certificate contents."
  validation {
    condition     = var.arc_vault_cert_version == null ? true : can(regex("^[0-9a-f]{32}$", var.arc_vault_cert_version))
    error_message = "Use the 32-character bootstrap Key Vault certificate version."
  }
}
