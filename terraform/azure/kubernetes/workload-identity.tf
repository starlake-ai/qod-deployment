# The federated credentials that let the module's service accounts sign in
# as the stack's identities. Their subjects come from the module's outputs,
# which are known at plan time, so they are created alongside the Helm
# releases. Entra accepts a new credential within seconds; role assignments
# can take up to 30 minutes to apply (the first Blob call may get a 403).

resource "azurerm_federated_identity_credential" "qod" {
  name                      = "qod-service-account"
  user_assigned_identity_id = azurerm_user_assigned_identity.qod.id
  issuer                    = azurerm_kubernetes_cluster.this.oidc_issuer_url
  subject                   = "system:serviceaccount:${module.qod.service_account.namespace}:${module.qod.service_account.name}"
  audience                  = ["api://AzureADTokenExchange"]
}

resource "azurerm_federated_identity_credential" "collector" {
  count                     = local.azure_monitor ? 1 : 0
  name                      = "otel-collector"
  user_assigned_identity_id = azurerm_user_assigned_identity.collector[0].id
  issuer                    = azurerm_kubernetes_cluster.this.oidc_issuer_url
  subject                   = "system:serviceaccount:${module.qod.collector_service_account.namespace}:${module.qod.collector_service_account.name}"
  audience                  = ["api://AzureADTokenExchange"]
}
