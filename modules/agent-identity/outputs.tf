output "app" {
  description = "App folder name; the IaC pipeline writes the identity into this app's manifest."
  value       = var.app
}

# The record for Control Tower (POST /environment-records). iam_roles are the
# project roles; iam_bindings are the roles of the account on resources, with
# the same full resource names that read-iam.sh reports at deploy time.
output "ct_record" {
  value = {
    runtime               = "cloud_run"
    gcp_project           = var.project_id
    service_account_email = google_service_account.agent.email
    iam_roles             = sort(var.roles)
    iam_bindings = [{
      resource  = "//secretmanager.googleapis.com/projects/${var.project_id}/secrets/${local.secret_id}"
      role      = "roles/secretmanager.secretAccessor"
      condition = null
    }]
    litellm_key_secret_name = local.secret_id
    litellm_key_alias       = local.key_alias
    budget                  = var.budget
    config_repo_folder      = "AIPC/cloudrun-athena-${var.environment}/${var.app}"
  }
}
