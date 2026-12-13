#!/usr/bin/env bash
# One-time bootstrap for Azure. Run it in Azure Cloud Shell (Bash):
#   ./infra/bootstrap/azure-bootstrap.sh <github-owner>/<repo>
#
# Creates what Terraform needs before it can run (listed in the README):
#   1. Resource provider registrations
#   2. Storage account + container for the Terraform remote state
#   3. Entra ID app + service principal for GitHub Actions, with OIDC federated
#      credentials (main branch + pull requests) - no client secret
#   4. Role assignments for that identity (subscription) + Microsoft Graph
#      Application.ReadWrite.All so Terraform can manage the app registration
#   5. GitHub Actions variables (if the GitHub CLI is logged in)
set -euo pipefail

GITHUB_REPO="${1:?Usage: $0 <github-owner>/<repo>}"
LOCATION="${LOCATION:-swedencentral}"
TFSTATE_RG="rg-tfstate"
CI_APP_NAME="gh-actions-photogallery"
GRAPH_APP_ID="00000003-0000-0000-c000-000000000000"

SUB_ID=$(az account show --query id -o tsv)
TENANT_ID=$(az account show --query tenantId -o tsv)
TFSTATE_ACCOUNT="sttfstate${SUB_ID:0:8}"
TFSTATE_ACCOUNT="${TFSTATE_ACCOUNT//-/}"

echo "Subscription: $SUB_ID"
echo "Tenant:       $TENANT_ID"
echo "GitHub repo:  $GITHUB_REPO"

echo
echo "==> 1/5 Registering resource providers"
for ns in Microsoft.Storage Microsoft.App Microsoft.ContainerRegistry Microsoft.KeyVault Microsoft.OperationalInsights Microsoft.ManagedIdentity; do
  az provider register --namespace "$ns" --output none
  echo "    $ns"
done
az provider register --namespace Microsoft.Storage --wait --output none

echo
echo "==> 2/5 Terraform state storage ($TFSTATE_ACCOUNT)"
az group create --name "$TFSTATE_RG" --location "$LOCATION" --tags project=photogallery purpose=tfstate --output none
if ! az storage account show --name "$TFSTATE_ACCOUNT" --resource-group "$TFSTATE_RG" --output none 2>/dev/null; then
  az storage account create \
    --name "$TFSTATE_ACCOUNT" \
    --resource-group "$TFSTATE_RG" \
    --location "$LOCATION" \
    --sku Standard_LRS \
    --min-tls-version TLS1_2 \
    --allow-blob-public-access false \
    --output none
fi
az storage account blob-service-properties update --account-name "$TFSTATE_ACCOUNT" --resource-group "$TFSTATE_RG" --enable-versioning true --output none
az storage container create --name tfstate --account-name "$TFSTATE_ACCOUNT" --auth-mode key --output none

echo
echo "==> 3/5 GitHub Actions identity ($CI_APP_NAME) with OIDC federated credentials"
CI_APP_ID=$(az ad app list --display-name "$CI_APP_NAME" --query "[0].appId" -o tsv)
if [ -z "$CI_APP_ID" ]; then
  CI_APP_ID=$(az ad app create --display-name "$CI_APP_NAME" --query appId -o tsv)
fi
CI_SP_ID=$(az ad sp list --filter "appId eq '$CI_APP_ID'" --query "[0].id" -o tsv)
if [ -z "$CI_SP_ID" ]; then
  CI_SP_ID=$(az ad sp create --id "$CI_APP_ID" --query id -o tsv)
fi

add_federated_credential() {
  local name="$1" subject="$2"
  if az ad app federated-credential list --id "$CI_APP_ID" --query "[].name" -o tsv | grep -qx "$name"; then
    echo "    $name already exists"
  else
    az ad app federated-credential create --id "$CI_APP_ID" --output none --parameters "{
      \"name\": \"$name\",
      \"issuer\": \"https://token.actions.githubusercontent.com\",
      \"subject\": \"$subject\",
      \"audiences\": [\"api://AzureADTokenExchange\"]
    }"
    echo "    $name -> $subject"
  fi
}
add_federated_credential "github-main" "repo:${GITHUB_REPO}:ref:refs/heads/main"
add_federated_credential "github-pull-request" "repo:${GITHUB_REPO}:pull_request"

# Newer GitHub repositories send an immutable, ID-based subject claim:
#   repo:<owner>@<ownerId>/<repo>@<repoId>:ref:refs/heads/main
GH_IDS=""
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  GH_IDS=$(gh api "repos/${GITHUB_REPO}" --jq '"\(.owner.login)@\(.owner.id)/\(.name)@\(.id)"' 2>/dev/null || true)
fi
if [ -n "$GH_IDS" ]; then
  add_federated_credential "gh-ids-main" "repo:${GH_IDS}:ref:refs/heads/main"
  add_federated_credential "gh-ids-pr" "repo:${GH_IDS}:pull_request"
fi

echo
echo "==> 4/5 Permissions for the GitHub Actions identity"
echo "    waiting 30s for the new service principal to replicate..."
sleep 30
for role in "Contributor" "User Access Administrator"; do
  az role assignment create \
    --assignee-object-id "$CI_SP_ID" \
    --assignee-principal-type ServicePrincipal \
    --role "$role" \
    --scope "/subscriptions/$SUB_ID" \
    --output none 2>/dev/null && echo "    $role: assigned" || echo "    $role: already assigned"
done

GRAPH_SP_ID=$(az ad sp show --id "$GRAPH_APP_ID" --query id -o tsv)
GRAPH_ROLE_ID=$(az ad sp show --id "$GRAPH_APP_ID" --query "appRoles[?value=='Application.ReadWrite.All'].id | [0]" -o tsv)
if az rest --method GET --uri "https://graph.microsoft.com/v1.0/servicePrincipals/$CI_SP_ID/appRoleAssignments" \
  --query "value[?appRoleId=='$GRAPH_ROLE_ID'] | length(@)" -o tsv | grep -qx "1"; then
  echo "    Graph Application.ReadWrite.All: already granted"
else
  az rest --method POST \
    --uri "https://graph.microsoft.com/v1.0/servicePrincipals/$CI_SP_ID/appRoleAssignments" \
    --headers "Content-Type=application/json" \
    --body "{\"principalId\":\"$CI_SP_ID\",\"resourceId\":\"$GRAPH_SP_ID\",\"appRoleId\":\"$GRAPH_ROLE_ID\"}" \
    --output none
  echo "    Graph Application.ReadWrite.All: granted (admin consent)"
fi

echo
echo "==> 5/5 GitHub Actions variables"
set_var() {
  if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    gh variable set "$1" --body "$2" --repo "$GITHUB_REPO" && echo "    $1 set"
  else
    echo "    $1 = $2   (set it by hand: repo Settings > Secrets and variables > Actions > Variables)"
  fi
}
set_var AZURE_CLIENT_ID "$CI_APP_ID"
set_var AZURE_TENANT_ID "$TENANT_ID"
set_var AZURE_SUBSCRIPTION_ID "$SUB_ID"
set_var TFSTATE_RG "$TFSTATE_RG"
set_var TFSTATE_ACCOUNT "$TFSTATE_ACCOUNT"
set_var AWS_REGION "eu-north-1"

echo
echo "Azure bootstrap finished."
echo "Waiting for Microsoft.App to finish registering (can take a few minutes)..."
az provider register --namespace Microsoft.App --wait --output none
echo "Done."
