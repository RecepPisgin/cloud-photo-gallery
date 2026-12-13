#!/usr/bin/env bash
# One-time bootstrap for AWS. Run it in AWS CloudShell:
#   bash aws-bootstrap.sh <github-owner>/<repo>
#
# Creates what Terraform needs before it can run (listed in the README):
#   1. IAM OIDC identity provider for GitHub Actions (token.actions.githubusercontent.com)
#   2. IAM role that only GitHub Actions runs of this repository can assume - no access keys
set -euo pipefail

GITHUB_REPO="${1:?Usage: $0 <github-owner>/<repo>}"
ROLE_NAME="gh-actions-photogallery"
GITHUB_OWNER="${GITHUB_REPO%%/*}"
GITHUB_NAME="${GITHUB_REPO##*/}"

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
PROVIDER_ARN="arn:aws:iam::${ACCOUNT_ID}:oidc-provider/token.actions.githubusercontent.com"

echo "AWS account: $ACCOUNT_ID"
echo "GitHub repo: $GITHUB_REPO"

echo
echo "==> 1/2 GitHub OIDC identity provider"
if aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$PROVIDER_ARN" >/dev/null 2>&1; then
  echo "    already exists"
else
  aws iam create-open-id-connect-provider \
    --url https://token.actions.githubusercontent.com \
    --client-id-list sts.amazonaws.com >/dev/null
  echo "    created"
fi

echo
echo "==> 2/2 IAM role for GitHub Actions ($ROLE_NAME)"
TRUST_POLICY=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": { "Federated": "${PROVIDER_ARN}" },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": { "token.actions.githubusercontent.com:aud": "sts.amazonaws.com" },
        "StringLike": {
          "token.actions.githubusercontent.com:sub": [
            "repo:${GITHUB_REPO}:*",
            "repo:${GITHUB_OWNER}@*/${GITHUB_NAME}@*:*"
          ]
        }
      }
    }
  ]
}
EOF
)

if aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
  aws iam update-assume-role-policy --role-name "$ROLE_NAME" --policy-document "$TRUST_POLICY"
  echo "    trust policy updated"
else
  aws iam create-role \
    --role-name "$ROLE_NAME" \
    --assume-role-policy-document "$TRUST_POLICY" \
    --description "GitHub Actions (OIDC) deploy role for ${GITHUB_REPO}" >/dev/null
  echo "    role created"
fi
aws iam attach-role-policy --role-name "$ROLE_NAME" --policy-arn arn:aws:iam::aws:policy/AdministratorAccess

ROLE_ARN=$(aws iam get-role --role-name "$ROLE_NAME" --query Role.Arn --output text)
echo
echo "AWS bootstrap finished."
echo "Set this GitHub Actions variable:"
echo "    AWS_ROLE_ARN = $ROLE_ARN"
