variable "subscription_id" {
  type        = string
  description = "Azure subscription; bootstrap defaults to the selected CLI subscription and requires it to match."
  validation {
    condition     = can(regex("^[0-9a-fA-F-]{36}$", var.subscription_id))
    error_message = "Set a subscription UUID."
  }
}

variable "prefix" {
  type        = string
  default     = "arcdemo"
  description = "Unique short lowercase resource prefix."
  validation {
    condition     = can(regex("^[a-z][a-z0-9]{2,11}$", var.prefix))
    error_message = "Use 3-12 lowercase letters/digits, starting with a letter."
  }
}

variable "location" {
  type    = string
  default = "westeurope"
}

variable "operator_api_cidrs" {
  type        = list(string)
  description = "Operator public IPv4 egress ranges for GitHub credential import, /24 or narrower; also used for AKS."
  validation {
    condition = length(var.operator_api_cidrs) > 0 && alltrue([
      for cidr in var.operator_api_cidrs :
      can(cidrnetmask(cidr)) && try(tonumber(split("/", cidr)[1]) >= 24, false)
    ])
    error_message = "Supply actual approved operator IPv4 CIDRs /24 or narrower; no unrestricted vault endpoint."
  }
}

variable "github_repository" {
  type        = string
  description = "Exact GitHub owner/repository trusted to deploy."
  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "Use owner/repository, not a URL or wildcard."
  }
}

variable "github_oidc_subject_prefix" {
  type        = string
  description = "GitHub's exact default OIDC repository subject prefix, discovered by bootstrap."
  validation {
    condition     = can(regex("^repo:[A-Za-z0-9_.-]+(@[0-9]+)?/[A-Za-z0-9_.-]+(@[0-9]+)?$", var.github_oidc_subject_prefix))
    error_message = "Use an exact GitHub repository subject prefix, with optional numeric owner and repository IDs."
  }
}

variable "monthly_budget_amount" {
  type        = number
  default     = 100
  description = "Monthly alert in subscription billing currency, including managed-node resources; null explicitly disables for unsupported subscription offers. Not a spending cap."
  validation {
    condition     = var.monthly_budget_amount == null ? true : var.monthly_budget_amount > 0
    error_message = "Use a positive monthly alert amount or null for an explicitly unsupported offer."
  }
}

variable "environments" {
  type    = set(string)
  default = ["demo"]
  validation {
    condition = (
      length(var.environments) > 0 && length(var.environments) <= 256 &&
      alltrue([for name in var.environments :
        can(regex("^[a-z][a-z0-9-]{1,18}[a-z0-9]$", name)) && !strcontains(name, "--") &&
      name != "bootstrap" && !endswith(name, "-plans")])
    )
    error_message = "Use 1-256 environments, each with 3-20 lowercase letters/digits/hyphens, no trailing/doubled hyphens; bootstrap and the -plans storage-container suffix are reserved."
  }
}
