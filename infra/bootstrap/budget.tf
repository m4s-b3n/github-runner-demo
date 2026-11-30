resource "azurerm_consumption_budget_subscription" "demo" {
  for_each        = var.monthly_budget_amount == null ? toset([]) : var.environments
  name            = "${var.prefix}-${each.key}-cost-alert"
  subscription_id = "/subscriptions/${var.subscription_id}"
  amount          = var.monthly_budget_amount
  time_grain      = "Monthly"
  time_period {
    start_date = formatdate("YYYY-MM-01'T'00:00:00Z", plantimestamp())
    end_date   = "2035-12-01T00:00:00Z"
  }
  filter {
    dimension {
      name = "ResourceGroupName"
      values = [
        azurerm_resource_group.environment[each.key].name,
        "${azurerm_resource_group.environment[each.key].name}-nodes",
        azurerm_resource_group.state.name,
      ]
    }
  }
  notification {
    enabled        = true
    operator       = "GreaterThanOrEqualTo"
    threshold      = 80
    threshold_type = "Actual"
    contact_roles  = ["Owner"]
  }
  notification {
    enabled        = true
    operator       = "GreaterThanOrEqualTo"
    threshold      = 100
    threshold_type = "Actual"
    contact_roles  = ["Owner"]
  }
  lifecycle {
    # Keep the original creation period as months pass; the budget itself
    # resets monthly. A later bootstrap rerun must not move its start date.
    ignore_changes = [time_period[0].start_date]
  }
}
