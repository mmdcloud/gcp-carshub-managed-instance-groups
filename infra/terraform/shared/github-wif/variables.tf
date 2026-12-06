variable "project_id" {
  description = "GCP project ID where Workload Identity Federation and MIGs reside."
  type        = string
}

variable "location" {
  description = "Default GCP region for the deployment artifact bucket."
  type        = string
  default     = "us-central1"
}

variable "github_owner" {
  description = "GitHub organization or username that owns the repository."
  type        = string
}

variable "github_repository" {
  description = "GitHub repository name (without owner)."
  type        = string
}

variable "allowed_environments" {
  description = "Optional list of GitHub Environment names allowed to impersonate the deployer SAs. Leave empty to allow any branch/environment in the repository."
  type        = list(string)
  default     = []
}

variable "create_artifact_bucket" {
  description = "Create a private, versioned GCS bucket for immutable CI/CD release tarballs and SBOMs."
  type        = bool
  default     = true
}

variable "artifact_retention_days" {
  description = "Number of days to retain noncurrent/old release artifacts in GCS."
  type        = number
  default     = 30
}

variable "vm_service_account_emails" {
  description = "Optional list of VM runtime service account emails (frontend/backend) to scope iam.serviceAccountUser and GCS objectViewer bindings."
  type        = list(string)
  default     = []
}
