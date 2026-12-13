# ☁️ Cloud Photo Gallery — a multi-cloud web app on Azure + AWS

**Author:** Recep Pisgin (individual project)
**Demo video (≤10 min):** `[<ADD YOUTUBE UNLISTED LINK HERE>](https://youtu.be/7gIcsuhY4UQ)`
**Live app (while deployed):** https://stweb4hms9d.z1.web.core.windows.net/  
**API health:** https://ca-photogallery-api.kindsea-4c9f3b93.swedencentral.azurecontainerapps.io/api/health

A small photo gallery with a real purpose: you sign in with your Microsoft (Entra ID) account, upload photos to private cloud storage, and browse only your own photos. Every upload triggers a serverless function that processes it and updates the database.

The point of the project is the cloud architecture: two providers, each hosting real components that talk to each other, everything created with Terraform and deployed by GitHub Actions through OIDC, with no secrets in the code, repository or settings.

---

## Architecture

```mermaid
flowchart LR
    user([👤 User's browser])

    subgraph azure["Microsoft Azure (Sweden Central)"]
        web["Web interface<br/>Storage static website<br/>HTML + JS + MSAL"]
        entra["Microsoft Entra ID<br/>app registration<br/>(SPA + API scope)"]
        api["Backend API<br/>Azure Container Apps<br/>Node.js, scales to 0"]
        kv["Azure Key Vault<br/>AWS access key"]
        acr["Container Registry<br/>API image"]
    end

    subgraph aws["Amazon Web Services (eu-north-1)"]
        s3[("Private S3 bucket<br/>uploaded photos")]
        lambda["AWS Lambda<br/>process-upload<br/>(S3 event trigger)"]
        ddb[("DynamoDB<br/>photo metadata")]
    end

    ga["Google Analytics 4<br/>custom events"]
    gh["GitHub Actions<br/>Terraform + deploy (OIDC)"]

    user -->|"1. loads app"| web
    user -->|"2. sign in"| entra
    user -->|"3. API calls + access token"| api
    api -->|"validates JWT (JWKS)"| entra
    kv -->|"Key Vault reference<br/>(managed identity)"| api
    acr -->|"image pull (managed identity)"| api
    api -->|"4. read/write metadata"| ddb
    api -->|"5. presigned upload/view URLs"| s3
    user -->|"6. PUT photo (presigned URL)"| s3
    s3 -->|"7. ObjectCreated event"| lambda
    lambda -->|"8. mark processed + size"| ddb
    user -.->|"login / upload_photo / delete_photo"| ga
    gh -.->|"OIDC, no secrets"| azure
    gh -.->|"OIDC, no secrets"| aws
```

### Upload flow
1. The browser asks the API (`POST /api/photos`) for an upload slot. The API checks the Entra ID token, writes a `pending` row to DynamoDB and returns a presigned S3 `PUT` URL that is valid for 5 minutes.
2. The browser uploads the file straight to the **private** S3 bucket with that URL.
3. S3 emits an `ObjectCreated` event → **Lambda** reads the object metadata and sets the row to `processed` (with size and content type).
4. The gallery (`GET /api/photos`) lists the user's rows and returns short-lived presigned `GET` URLs (15 minutes) for processed photos.
5. The front end sends the GA4 custom event `upload_photo`.

## Which component runs on which cloud, and why

| Component | Cloud | Service | Why here |
|---|---|---|---|
| Web interface | Azure | Storage account static website (`$web`) | Free-tier friendly, HTTPS endpoint, deployed with the same Azure OIDC login as the rest of Azure |
| Backend API | Azure | Azure Container Apps (Consumption, min replicas 0) | Serverless containers that scale to zero; a plain Node.js container is easy to test locally |
| Container images | Azure | Azure Container Registry (Basic) | Private registry, pulled by the API with a managed identity (no registry password) |
| Authentication | Azure | Microsoft Entra ID app registration (SPA + exposed API scope `access_as_user`) | Required by the brief; the API validates signature, issuer, audience and scope of the v2 access token |
| Secrets | Azure | Azure Key Vault (RBAC) | Holds the AWS access key used by the API; Container Apps reads it through a Key Vault reference with a user-assigned managed identity |
| Object storage | AWS | Amazon S3, private bucket (all public access blocked, SSE-S3) | Presigned URLs keep the bucket private while letting the browser upload directly |
| Serverless function | AWS | AWS Lambda (Node.js 22) triggered by **S3 ObjectCreated** events | Event-driven (not HTTP); S3 → Lambda is the natural trigger |
| Database | AWS | Amazon DynamoDB (on-demand) | Serverless, always-free tier, and the Lambda can update it in the same cloud |
| Analytics | Google | Google Analytics 4 (`gtag.js`) | Custom events `login`, `upload_photo`, `delete_photo` |
| IaC | both | Terraform (azurerm, azuread, aws) with remote state in Azure Storage | One stack, both providers, so cross-cloud values (S3 CORS origin ← Azure web URL, Key Vault ← AWS key) are wired without copy-paste |
| CI/CD | both | GitHub Actions with OIDC to Azure **and** AWS | No cloud credentials stored in GitHub |

**How the two clouds talk:** the Azure-hosted API calls AWS DynamoDB and S3 (AWS SDK v3), and the browser uploads to S3 using URLs signed by the Azure API. Terraform also wires them together: the S3 CORS rule allows the Azure front-end origin, and the AWS access key for the API is written to Azure Key Vault.

## Repository layout

```
app/
  api/                  Node.js API (Dockerfile) → Azure Container Apps
  frontend/             Static web app (MSAL.js + GA4) → Azure Storage static website
  lambda/process-upload Lambda handler (S3 event) → AWS Lambda
infra/
  bootstrap/            One-time scripts for things Terraform needs before it can run
  terraform/            All app resources on Azure and AWS (azure.tf, aws.tf)
.github/workflows/
  pr.yml                On pull requests: code checks, secret scan, fmt, validate, terraform plan (commented on the PR)
  deploy.yml            On merge to main: terraform apply, build/push image, roll out API, upload front end, smoke test
  destroy.yml           Manual: terraform destroy
```

## Security and secrets

- **No secrets in code, repository or GitHub.** GitHub Actions logs in to Azure (federated credential on an Entra app) and to AWS (IAM OIDC provider + role) with short-lived OIDC tokens. The repository only has non-secret *variables* (IDs, names).
- **The only application secret** is the AWS access key for the API. Terraform creates it for a least-privilege IAM user (DynamoDB on one table, S3 on `uploads/*` only) and stores it directly in **Azure Key Vault**. Container Apps references it by Key Vault URI with a managed identity, so the value never appears in app settings.
- `config.js` for the front end is generated at deploy time and contains only public values (API URL, client ID, tenant ID, GA4 measurement ID).
- Pull requests run a **gitleaks** secret scan over the full history.
- The S3 bucket blocks all public access; photos are only reachable through presigned URLs that expire.
- The API rejects requests without a valid Entra ID v2 token for this app (`aud`), from this tenant (`iss`), with the `access_as_user` scope.

## CI/CD

| Event | Workflow | What happens |
|---|---|---|
| Pull request to `main` | `pr.yml` | JS syntax checks, API dependency install, Docker build, gitleaks, `terraform fmt -check`, `terraform validate`, then **`terraform plan`** with OIDC to both clouds; the plan is posted as a PR comment |
| Merge / push to `main` | `deploy.yml` | `terraform apply`, build and push the API image to ACR, `az containerapp update`, generate `config.js`, upload the front end, smoke test `/api/health` |
| Manual | `destroy.yml` | `terraform destroy` (type `destroy` to confirm) |

## How to deploy

Everything below runs in the browser: **Azure Cloud Shell** (has `az`, `git`, `gh`, `terraform`) and **AWS CloudShell** (has `aws`).

1. **Budgets first:** create a USD 5 monthly budget alert in Azure Cost Management and in AWS Budgets.
2. **Create the GitHub repository** and push this code (Azure Cloud Shell):
   ```bash
   gh auth login
   gh repo create <owner>/cloud-photo-gallery --public --source . --remote origin
   ```
3. **Azure bootstrap** (Azure Cloud Shell, in the repo folder):
   ```bash
   bash infra/bootstrap/azure-bootstrap.sh <owner>/cloud-photo-gallery
   ```
4. **AWS bootstrap** (AWS CloudShell, upload `infra/bootstrap/aws-bootstrap.sh`):
   ```bash
   bash aws-bootstrap.sh <owner>/cloud-photo-gallery
   ```
   Then set the printed role ARN: `gh variable set AWS_ROLE_ARN --body "<arn>"`.
5. **GA4:** create a GA4 web property and set `gh variable set GA_MEASUREMENT_ID --body "G-XXXXXXX"`.
6. **Deploy:** `git push origin main` → the *Deploy* workflow creates everything and prints the URLs in the run summary.
7. **Change flow:** create a branch, open a PR → *PR checks* posts the Terraform plan → merge → *Deploy* applies it.
8. **Tear down:** run the *Destroy (manual)* workflow, then delete `rg-tfstate` and the bootstrap identities if you are done for good.

### GitHub Actions variables (not secrets)

| Variable | Set by |
|---|---|
| `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID` | azure-bootstrap.sh |
| `TFSTATE_RG`, `TFSTATE_ACCOUNT`, `AWS_REGION` | azure-bootstrap.sh |
| `AWS_ROLE_ARN` | aws-bootstrap.sh output |
| `GA_MEASUREMENT_ID` | GA4 property |

## Resources created by hand (and why)

Everything the application uses is created by Terraform (`infra/terraform`). The items below must exist **before** Terraform can run, or are not cloud resources, so they are created once by the bootstrap scripts or in a web console:

| Resource | Where | Why it is not in Terraform |
|---|---|---|
| Resource group `rg-tfstate` + storage account `sttfstate…` + container `tfstate` | Azure | Holds the Terraform remote state; it must exist before `terraform init` (chicken-and-egg) |
| Entra app `gh-actions-photogallery` + service principal + federated credentials (main branch and pull requests, in both the classic `repo:owner/repo` and GitHub's newer ID-based `repo:owner@id/repo@id` subject formats) | Azure / Entra ID | The identity GitHub Actions uses to run Terraform; it cannot create itself |
| Role assignments for that identity (Contributor, User Access Administrator) + Microsoft Graph `Application.ReadWrite.All` | Azure / Entra ID | Permissions the CI identity needs before its first run; Graph app roles need admin consent |
| Resource provider registrations (Microsoft.App, …) | Azure | Subscription-level, one-time; Terraform is configured not to register providers |
| IAM OIDC provider `token.actions.githubusercontent.com` + role `gh-actions-photogallery` (trust policy limited to this repository's subject claims) | AWS | The identity GitHub Actions uses to run Terraform on AWS |
| Budget alerts (USD 5) | Azure + AWS | Required before building anything |
| GA4 property / web data stream | Google Analytics | Not an Azure/AWS resource |

## Cost

All services are on free tiers / free grants or cost cents. Region: Azure Sweden Central, AWS eu-north-1.

| Service | Pricing model | Expected cost for this project |
|---|---|---|
| Azure Storage static website + Terraform state | per GB + operations | < $0.01 |
| Azure Container Apps | free monthly grant (180k vCPU-s, 360k GiB-s, 2M requests), scales to 0 | $0 |
| Azure Container Registry Basic | ~$0.167 / day | ~$0.50 for 3 days |
| Azure Key Vault | $0.03 / 10k operations | < $0.01 |
| Log Analytics | 5 GB/month free per billing account | $0 |
| Entra ID app registrations | free | $0 |
| AWS S3 | free tier / cents | $0 |
| AWS Lambda | 1M requests/month always free | $0 |
| AWS DynamoDB on-demand | 25 GB always free | $0 |
| GitHub Actions | free for public repos | $0 |
| **Total** | | **< $1** (budget alerts at $5 on each cloud; course limit $30) |

**Actual cost screenshot:** `docs/cost-azure.png`, `docs/cost-aws.png` *(add after the demo)*

Things deliberately avoided: NAT gateways, Kubernetes clusters, VMs, provisioned databases, Azure Front Door/CloudFront.

## Contribution

| Member | Contribution |
|---|---|
| Recep Pisgin | Everything: architecture, application code (front end, API, Lambda), Terraform for Azure and AWS, GitHub Actions pipelines with OIDC, documentation and demo video |

## What I would improve

- Replace the AWS access key with **workload identity federation** (Azure managed identity token → AWS `AssumeRoleWithWebIdentity`), removing the last long-lived secret.
- Generate thumbnails in the Lambda (e.g. with `sharp`) and store them in a second prefix.
- Put the front end behind a CDN with a custom domain, and add automated end-to-end tests to the PR pipeline.
- Split Terraform into one stack per cloud with separate state files and least-privilege CI roles instead of Contributor/AdministratorAccess.
