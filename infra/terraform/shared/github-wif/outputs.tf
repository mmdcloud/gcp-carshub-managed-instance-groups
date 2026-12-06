output "workload_identity_provider" {
  description = "Full resource name to configure as GCP_WIF_PROVIDER in GitHub Actions."
  value       = google_iam_workload_identity_pool_provider.github_oidc.name
}

output "frontend_deployer_sa_email" {
  description = "Service account email to configure as GCP_FRONTEND_SERVICE_ACCOUNT."
  value       = google_service_account.deployers["frontend"].email
}

output "backend_deployer_sa_email" {
  description = "Service account email to configure as GCP_BACKEND_SERVICE_ACCOUNT."
  value       = google_service_account.deployers["backend"].email
}

output "artifact_bucket_name" {
  description = "GCS bucket name to configure as ARTIFACT_BUCKET (empty if disabled)."
  value       = var.create_artifact_bucket ? google_storage_bucket.deploy_artifacts[0].name : ""
}
