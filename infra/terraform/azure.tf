# ---------------------------------------------------------------------------
# Azure: front end, API, secrets and sign-in
# ---------------------------------------------------------------------------

data "azurerm_client_config" "current" {}

data "azuread_client_config" "current" {}

resource "random_string" "suffix" {
  length  = 6
  upper   = false
  special = false
  numeric = true
}

locals {
  suffix          = random_string.suffix.result
  name            = "${var.project}-${local.suffix}"
  frontend_origin = trimsuffix(azurerm_storage_account.web.primary_web_endpoint, "/")
  api_scope_name  = "access_as_user"

  tags = {
    project    = var.project
    managed_by = "terraform"
  }
}

resource "azurerm_resource_group" "app" {
  name     = "rg-${var.project}"
  location = var.azure_location
  tags     = local.tags
}

# ---------------------------------------------------------------------------
# Web interface: static website on Azure Storage
# ---------------------------------------------------------------------------

resource "azurerm_storage_account" "web" {
  name                     = "stweb${local.suffix}"
  resource_group_name      = azurerm_resource_group.app.name
  location                 = azurerm_resource_group.app.location
  account_tier             = "Standard"
  account_replication_type = "LRS"
  min_tls_version          = "TLS1_2"

  static_website {
    index_document     = "index.html"
    error_404_document = "index.html"
  }

  tags = local.tags
}

# ---------------------------------------------------------------------------
# Authentication: Entra ID app registration (SPA + API scope)
# ---------------------------------------------------------------------------

resource "random_uuid" "api_scope" {}

resource "azuread_application" "web" {
  display_name     = "photo-gallery-web"
  sign_in_audience = "AzureADMyOrg"
  owners           = [data.azuread_client_config.current.object_id]

  api {
    requested_access_token_version = 2

    oauth2_permission_scope {
      id                         = random_uuid.api_scope.result
      value                      = local.api_scope_name
      type                       = "User"
      enabled                    = true
      admin_consent_display_name = "Access the Photo Gallery API"
      admin_consent_description  = "Allows the app to call the Photo Gallery API on behalf of the signed-in user."
      user_consent_display_name  = "Access the Photo Gallery API"
      user_consent_description   = "Allows the app to call the Photo Gallery API on your behalf."
    }
  }

  single_page_application {
    redirect_uris = [
      azurerm_storage_account.web.primary_web_endpoint,
      "http://localhost:5500/",
    ]
  }

  lifecycle {
    ignore_changes = [identifier_uris]
  }
}

resource "azuread_application_identifier_uri" "web" {
  application_id = azuread_application.web.id
  identifier_uri = "api://${azuread_application.web.client_id}"
}

resource "azuread_service_principal" "web" {
  client_id                    = azuread_application.web.client_id
  owners                       = [data.azuread_client_config.current.object_id]
  app_role_assignment_required = false
}

# ---------------------------------------------------------------------------
# Identity used by the API (Key Vault + container registry access)
# ---------------------------------------------------------------------------

resource "azurerm_user_assigned_identity" "api" {
  name                = "id-${var.project}-api"
  resource_group_name = azurerm_resource_group.app.name
  location            = azurerm_resource_group.app.location
  tags                = local.tags
}

# ---------------------------------------------------------------------------
# Secrets: Azure Key Vault (RBAC mode)
# ---------------------------------------------------------------------------

resource "azurerm_key_vault" "main" {
  name                       = "kv-${local.name}"
  resource_group_name        = azurerm_resource_group.app.name
  location                   = azurerm_resource_group.app.location
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  sku_name                   = "standard"
  enable_rbac_authorization  = true
  purge_protection_enabled   = false
  soft_delete_retention_days = 7
  tags                       = local.tags
}

# The CI identity writes the secrets.
resource "azurerm_role_assignment" "kv_ci_officer" {
  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

# The API identity can only read them.
resource "azurerm_role_assignment" "kv_api_reader" {
  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.api.principal_id
}

# ---------------------------------------------------------------------------
# Container registry for the API image
# ---------------------------------------------------------------------------

resource "azurerm_container_registry" "main" {
  name                = "acr${replace(local.name, "-", "")}"
  resource_group_name = azurerm_resource_group.app.name
  location            = azurerm_resource_group.app.location
  sku                 = "Basic"
  admin_enabled       = false
  tags                = local.tags
}

resource "azurerm_role_assignment" "acr_pull" {
  scope                = azurerm_container_registry.main.id
  role_definition_name = "AcrPull"
  principal_id         = azurerm_user_assigned_identity.api.principal_id
}

# Azure RBAC needs a moment to propagate before the roles are used.
resource "time_sleep" "rbac_propagation" {
  create_duration = "90s"

  depends_on = [
    azurerm_role_assignment.kv_ci_officer,
    azurerm_role_assignment.kv_api_reader,
    azurerm_role_assignment.acr_pull,
  ]
}

resource "azurerm_key_vault_secret" "aws_access_key_id" {
  name         = "aws-access-key-id"
  value        = aws_iam_access_key.api.id
  key_vault_id = azurerm_key_vault.main.id

  depends_on = [time_sleep.rbac_propagation]
}

resource "azurerm_key_vault_secret" "aws_secret_access_key" {
  name         = "aws-secret-access-key"
  value        = aws_iam_access_key.api.secret
  key_vault_id = azurerm_key_vault.main.id

  depends_on = [time_sleep.rbac_propagation]
}

# ---------------------------------------------------------------------------
# Backend: Azure Container Apps (scales to zero)
# ---------------------------------------------------------------------------

resource "azurerm_log_analytics_workspace" "main" {
  name                = "log-${local.name}"
  resource_group_name = azurerm_resource_group.app.name
  location            = azurerm_resource_group.app.location
  sku                 = "PerGB2018"
  retention_in_days   = 30
  tags                = local.tags
}

resource "azurerm_container_app_environment" "main" {
  name                       = "cae-${local.name}"
  resource_group_name        = azurerm_resource_group.app.name
  location                   = azurerm_resource_group.app.location
  log_analytics_workspace_id = azurerm_log_analytics_workspace.main.id
  tags                       = local.tags
}

resource "azurerm_container_app" "api" {
  name                         = "ca-${var.project}-api"
  resource_group_name          = azurerm_resource_group.app.name
  container_app_environment_id = azurerm_container_app_environment.main.id
  revision_mode                = "Single"
  tags                         = local.tags

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.api.id]
  }

  registry {
    server   = azurerm_container_registry.main.login_server
    identity = azurerm_user_assigned_identity.api.id
  }

  # Secret values are not stored in the app: they are references to Key Vault.
  secret {
    name                = "aws-access-key-id"
    identity            = azurerm_user_assigned_identity.api.id
    key_vault_secret_id = azurerm_key_vault_secret.aws_access_key_id.versionless_id
  }

  secret {
    name                = "aws-secret-access-key"
    identity            = azurerm_user_assigned_identity.api.id
    key_vault_secret_id = azurerm_key_vault_secret.aws_secret_access_key.versionless_id
  }

  ingress {
    external_enabled = true
    target_port      = 80
    transport        = "auto"

    traffic_weight {
      latest_revision = true
      percentage      = 100
    }
  }

  template {
    min_replicas = 0
    max_replicas = 1

    container {
      name   = "api"
      image  = var.api_image
      cpu    = 0.25
      memory = "0.5Gi"

      env {
        name  = "AWS_REGION"
        value = var.aws_region
      }
      env {
        name  = "TABLE_NAME"
        value = aws_dynamodb_table.photos.name
      }
      env {
        name  = "BUCKET_NAME"
        value = aws_s3_bucket.uploads.bucket
      }
      env {
        name  = "ENTRA_TENANT_ID"
        value = data.azurerm_client_config.current.tenant_id
      }
      env {
        name  = "ENTRA_CLIENT_ID"
        value = azuread_application.web.client_id
      }
      env {
        name  = "ALLOWED_ORIGIN"
        value = local.frontend_origin
      }
      env {
        name        = "AWS_ACCESS_KEY_ID"
        secret_name = "aws-access-key-id"
      }
      env {
        name        = "AWS_SECRET_ACCESS_KEY"
        secret_name = "aws-secret-access-key"
      }
    }
  }

  # The deploy workflow rolls out new images with `az containerapp update`.
  lifecycle {
    ignore_changes = [template[0].container[0].image]
  }

  depends_on = [time_sleep.rbac_propagation]
}
