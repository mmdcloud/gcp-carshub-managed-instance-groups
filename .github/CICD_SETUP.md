# CarsHub DevSecOps CI/CD & Workload Identity Federation Setup

This repository uses **separate, decoupled DevSecOps pipelines** for the Frontend (Next.js) and Backend (NestJS) services, authenticating to Google Cloud Platform exclusively via **Workload Identity Federation (OIDC)** with zero long-lived service account JSON keys.

---

## Architecture Overview

| Service | Workflow | Paths Triggering Run | Target Regional MIG | Health Check Path |
| --- | --- | --- | --- | --- |
| **Frontend** | `.github/workflows/frontend-ci-cd.yml` | `src/frontend/**`, `infra/terraform/scripts/user_data_frontend.sh` | `carshub-frontend-mig-<env>-mig` | `/auth/signin` |
| **Backend** | `.github/workflows/backend-ci-cd.yml` | `src/backend/api/**`, `infra/terraform/scripts/user_data_backend.sh` | `carshub-backend-mig-<env>-mig` | `/` |

Shared reusable workflows:
- `.github/workflows/_reusable-node-devsecops.yml` — Secret scanning (Gitleaks), ShellCheck, Trivy FS/IaC scan, CodeQL SAST, `npm audit`, lint, typecheck/tests, build, CycloneDX SBOM, SHA-256 checksum, and SLSA build provenance attestation.
- `.github/workflows/_reusable-gcp-mig-deploy.yml` — WIF OIDC auth, artifact integrity verification, optional GCS artifact upload, immutable Instance Template cloning, zero-downtime proactive MIG rolling update (`--max-surge=3 --max-unavailable=0`), LB smoke test, automatic rollback on failure, and template pruning.

---

## 1. Provision GCP Workload Identity Federation (Terraform)

Navigate to `infra/terraform/shared/github-wif`:

```bash
cd infra/terraform/shared/github-wif
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars (optionally set vm_service_account_emails and allowed_environments)
terraform init
terraform apply
```

This creates:
- Workload Identity Pool (`github-actions-pool`) and OIDC Provider (`github-oidc-provider`) restricted to your GitHub organization & repository.
- Custom least-privilege IAM role `carshubMigDeployer`.
- Separate deployer service accounts:
  - `carshub-gh-frontend-deploy@<project>.iam.gserviceaccount.com`
  - `carshub-gh-backend-deploy@<project>.iam.gserviceaccount.com`
- Private, versioned GCS artifact bucket (`carshub-deploy-artifacts-<project>`).

Capture the Terraform outputs:
```bash
terraform output
```

---

## 2. Configure GitHub Environments & Variables

Create three **GitHub Environments** in **Settings -> Environments**:
- `dev` (mapped from `develop` branch)
- `staging` (mapped from `staging` branch)
- `prod` (mapped from `main` branch — enable **Required reviewers** and restrict deployment branches to `main`)

Set the following **Variables** (or **Secrets**) on each environment (or at the repository level if shared across environments):

| Name | Required | Example Value | Notes |
| --- | --- | --- | --- |
| `GCP_WIF_PROVIDER` | Yes | `projects/123456789/locations/global/workloadIdentityPools/github-actions-pool/providers/github-oidc-provider` | From `terraform output workload_identity_provider` |
| `GCP_FRONTEND_SERVICE_ACCOUNT` | Yes | `carshub-gh-frontend-deploy@encoded-alpha-457108-e8.iam.gserviceaccount.com` | From `terraform output frontend_deployer_sa_email` |
| `GCP_BACKEND_SERVICE_ACCOUNT` | Yes | `carshub-gh-backend-deploy@encoded-alpha-457108-e8.iam.gserviceaccount.com` | From `terraform output backend_deployer_sa_email` |
| `GCP_PROJECT_ID` | Recommended | `encoded-alpha-457108-e8` | Defaults to `encoded-alpha-457108-e8` |
| `GCP_REGION` | Optional | `us-central1` | Defaults to `us-central1` (`us-east1` also supported) |
| `ARTIFACT_BUCKET` | Recommended | `carshub-deploy-artifacts-encoded-alpha-457108-e8` | If set, VMs fetch verified tarballs from GCS; if unset, VMs clone the exact tested commit SHA (`carshub-repo-ref`) |
| `FRONTEND_BASE_URL` | Optional | `http://<backend-lb-ip>` | Used if pre-building Next.js `.next/` in CI; omit to let VM build using Terraform's `.env` |
| `FRONTEND_CDN_URL` | Optional | `<cdn-ip-or-domain>` | Used with `FRONTEND_BASE_URL` |
| `FRONTEND_LB_URL` | Optional | `http://<frontend-lb-ip>` | Overrides auto-discovered forwarding rule IP for post-deploy smoke tests |
| `BACKEND_LB_URL` | Optional | `http://<backend-lb-ip>` | Overrides auto-discovered forwarding rule IP for post-deploy smoke tests |

> **Important when using `ARTIFACT_BUCKET`:** Grant the MIG VM service accounts `roles/storage.objectViewer` on the artifact bucket (pass `vm_service_account_emails` to `infra/terraform/shared/github-wif`).

---

## 3. Recommended Follow-Up Repo Improvements

- **Backend lockfile:** Commit `src/backend/api/package-lock.json` so `npm ci` and `npm audit` run deterministically without generating a temporary lockfile in CI.
- **Terraform state drift:** Because CI/CD updates the MIG's `instance_template` during app rollouts, consider adding `version` to `lifecycle.ignore_changes` in `infra/terraform/modules/mig/main.tf` if Terraform is only used for infrastructure provisioning.

---

## 4. Manual Deploys & Rollbacks

Use **Actions -> Frontend CI/CD (DevSecOps -> MIG)** or **Backend CI/CD (DevSecOps -> MIG) -> Run workflow**:
- Select `environment` (`dev`, `staging`, `prod`) and `region` (`us-central1`, `us-east1`).
- Optionally supply `git_ref` (an earlier commit SHA or tag) to roll back cleanly through the full DevSecOps scan & MIG rolling update.
- Toggle `dry_run: true` to verify WIF authentication, artifact checksums, and MIG inspection without modifying GCP resources.
