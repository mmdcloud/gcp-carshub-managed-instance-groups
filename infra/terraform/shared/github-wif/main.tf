data "google_project" "current" {
  project_id = var.project_id
}

locals {
  github_repo_full = "${var.github_owner}/${var.github_repository}"

  env_condition = length(var.allowed_environments) > 0 ? format(
    " && (%s)",
    join(" || ", [for env in var.allowed_environments : "assertion.environment == '${env}'"])
  ) : ""

  wif_attribute_condition = "assertion.repository_owner == '${var.github_owner}' && assertion.repository == '${local.github_repo_full}'${local.env_condition}"

  deployer_accounts = {
    frontend = {
      account_id   = "carshub-gh-frontend-deploy"
      display_name = "GitHub Actions Frontend MIG Deployer"
    }
    backend = {
      account_id   = "carshub-gh-backend-deploy"
      display_name = "GitHub Actions Backend MIG Deployer"
    }
  }
}

# -----------------------------------------------------------------------------------------
# Required IAM & STS APIs
# -----------------------------------------------------------------------------------------
resource "google_project_service" "wif_apis" {
  for_each = toset([
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "sts.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "compute.googleapis.com",
    "storage.googleapis.com",
  ])

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

# -----------------------------------------------------------------------------------------
# Workload Identity Pool & GitHub OIDC Provider
# -----------------------------------------------------------------------------------------
resource "google_iam_workload_identity_pool" "github" {
  project                   = var.project_id
  workload_identity_pool_id = "github-actions-pool"
  display_name              = "GitHub Actions WIF Pool"
  description               = "OIDC Workload Identity Pool for GitHub Actions CI/CD (no static keys)."

  depends_on = [google_project_service.wif_apis]
}

resource "google_iam_workload_identity_pool_provider" "github_oidc" {
  project                            = var.project_id
  workload_identity_pool_id          = google_iam_workload_identity_pool.github.workload_identity_pool_id
  workload_identity_pool_provider_id = "github-oidc-provider"
  display_name                       = "GitHub Actions OIDC Provider"
  description                        = "OIDC provider restricted to ${local.github_repo_full}"

  attribute_mapping = {
    "google.subject"             = "assertion.sub"
    "attribute.actor"            = "assertion.actor"
    "attribute.repository"       = "assertion.repository"
    "attribute.repository_owner" = "assertion.repository_owner"
    "attribute.ref"              = "assertion.ref"
    "attribute.environment"      = "assertion.environment"
  }

  attribute_condition = local.wif_attribute_condition

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }
}

# -----------------------------------------------------------------------------------------
# Least-Privilege Custom IAM Role for MIG Rolling Updates
# -----------------------------------------------------------------------------------------
resource "google_project_iam_custom_role" "mig_deployer" {
  project     = var.project_id
  role_id     = "carshubMigDeployer"
  title       = "CarsHub MIG Deployer"
  description = "Least-privilege role for cloning instance templates, rolling MIG updates, and smoke testing."

  permissions = [
    "compute.addresses.get",
    "compute.disks.create",
    "compute.forwardingRules.get",
    "compute.forwardingRules.list",
    "compute.globalOperations.get",
    "compute.images.get",
    "compute.images.getFromFamily",
    "compute.images.useReadOnly",
    "compute.instanceGroupManagers.get",
    "compute.instanceGroupManagers.list",
    "compute.instanceGroupManagers.update",
    "compute.instanceTemplates.create",
    "compute.instanceTemplates.delete",
    "compute.instanceTemplates.get",
    "compute.instanceTemplates.list",
    "compute.instanceTemplates.useReadOnly",
    "compute.instances.list",
    "compute.regionInstanceGroupManagers.get",
    "compute.regionInstanceGroupManagers.list",
    "compute.regionInstanceGroupManagers.update",
    "compute.regionOperations.get",
    "compute.subnetworks.use",
  ]

  depends_on = [google_project_service.wif_apis]
}

# -----------------------------------------------------------------------------------------
# Separate Service Accounts for Frontend and Backend Deployments
# -----------------------------------------------------------------------------------------
resource "google_service_account" "deployers" {
  for_each = local.deployer_accounts

  project      = var.project_id
  account_id   = each.value.account_id
  display_name = each.value.display_name
  description  = "Dedicated least-privilege deployer SA for ${each.key} MIG pipelines via WIF."

  depends_on = [google_project_service.wif_apis]
}

resource "google_project_iam_member" "deployer_mig_role" {
  for_each = google_service_account.deployers

  project = var.project_id
  role    = google_project_iam_custom_role.mig_deployer.id
  member  = "serviceAccount:${each.value.email}"
}

# Required to attach VM runtime Service Accounts when cloning an instance template.
# When vm_service_account_emails is provided, actAs is scoped strictly to those SAs.
resource "google_project_iam_member" "deployer_sa_user_project" {
  for_each = length(var.vm_service_account_emails) == 0 ? google_service_account.deployers : {}

  project = var.project_id
  role    = "roles/iam.serviceAccountUser"
  member  = "serviceAccount:${each.value.email}"
}

locals {
  vm_sa_bindings = flatten([
    for svc, sa in google_service_account.deployers : [
      for vm_sa in var.vm_service_account_emails : {
        key         = "${svc}-${vm_sa}"
        deployer_sa = sa.email
        vm_sa       = vm_sa
      }
    ]
  ])
}

resource "google_service_account_iam_member" "deployer_sa_user_scoped" {
  for_each = { for b in local.vm_sa_bindings : b.key => b }

  service_account_id = "projects/${var.project_id}/serviceAccounts/${each.value.vm_sa}"
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${each.value.deployer_sa}"
}

resource "google_service_account_iam_member" "wif_impersonation" {
  for_each = google_service_account.deployers

  service_account_id = each.value.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.github.name}/attribute.repository/${local.github_repo_full}"
}

# -----------------------------------------------------------------------------------------
# Private Versioned GCS Bucket for Immutable Release Artifacts & SBOMs
# -----------------------------------------------------------------------------------------
resource "google_storage_bucket" "deploy_artifacts" {
  count = var.create_artifact_bucket ? 1 : 0

  project                     = var.project_id
  name                        = "carshub-deploy-artifacts-${var.project_id}"
  location                    = var.location
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false

  versioning {
    enabled = true
  }

  lifecycle_rule {
    condition {
      age = var.artifact_retention_days
    }
    action {
      type = "Delete"
    }
  }

  depends_on = [google_project_service.wif_apis]
}

resource "google_storage_bucket_iam_member" "deployer_bucket_admin" {
  for_each = var.create_artifact_bucket ? google_service_account.deployers : {}

  bucket = google_storage_bucket.deploy_artifacts[0].name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${each.value.email}"
}

resource "google_storage_bucket_iam_member" "vm_bucket_viewer" {
  for_each = var.create_artifact_bucket ? toset(var.vm_service_account_emails) : []

  bucket = google_storage_bucket.deploy_artifacts[0].name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${each.value}"
}
