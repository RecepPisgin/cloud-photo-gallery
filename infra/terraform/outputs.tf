output "frontend_url" {
  value = azurerm_storage_account.web.primary_web_endpoint
}

output "api_url" {
  value = "https://${azurerm_container_app.api.ingress[0].fqdn}"
}

output "resource_group_name" {
  value = azurerm_resource_group.app.name
}

output "storage_account_name" {
  value = azurerm_storage_account.web.name
}

output "acr_name" {
  value = azurerm_container_registry.main.name
}

output "acr_login_server" {
  value = azurerm_container_registry.main.login_server
}

output "container_app_name" {
  value = azurerm_container_app.api.name
}

output "key_vault_name" {
  value = azurerm_key_vault.main.name
}

output "entra_client_id" {
  value = azuread_application.web.client_id
}

output "entra_tenant_id" {
  value = data.azurerm_client_config.current.tenant_id
}

output "s3_bucket" {
  value = aws_s3_bucket.uploads.bucket
}

output "dynamodb_table" {
  value = aws_dynamodb_table.photos.name
}

output "lambda_function" {
  value = aws_lambda_function.process_upload.function_name
}
