output "project_number" {
  description = "Used in deterministic run.app URLs (SERVICE-NUMBER.REGION.run.app)."
  value       = data.google_project.this.number
}

output "runtime_sa_email" {
  description = "LiteLLM gateway runtime account."
  value       = google_service_account.runtime.email
}

output "vpc_connector" {
  value = google_vpc_access_connector.connector.name
}

output "sql_connection_name" {
  description = "Value for run.googleapis.com/cloudsql-instances."
  value       = google_sql_database_instance.litellm.connection_name
}

output "gcs_bucket" {
  value = google_storage_bucket.data.name
}

output "artifact_registry" {
  value = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.images.repository_id}"
}

output "model_armor_template" {
  description = "Full name for the LiteLLM model_armor guardrail."
  value       = one(google_model_armor_template.default[*].name)
}

output "ct_job_accounts" {
  value = {
    eval   = google_service_account.ct_eval.email
    sanity = google_service_account.ct_sanity.email
  }
}

output "eval_buckets" {
  value = { for k, b in google_storage_bucket.eval : k => b.name }
}
