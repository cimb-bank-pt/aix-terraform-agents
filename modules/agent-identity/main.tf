# One agent's runtime identity for one environment (Control Tower stage 8 / 12):
#   service account  agt-<short>-<env>          the agent runs as it; no model access
#   project roles    var.roles                  approved roles only
#   key secret       litellm-key-<short>-<env>  the agent's LiteLLM virtual key
#   LiteLLM key      alias <short>-<env>        made inside the VPC by litellm-keyjob.sh
# The key value never enters the Terraform state: the key job writes it straight
# into the secret.

locals {
  account_id = "agt-${var.short}-${var.environment}"
  secret_id  = "litellm-key-${var.short}-${var.environment}"
  key_alias  = "${var.short}-${var.environment}"
  member     = "serviceAccount:${google_service_account.agent.email}"
  labels = {
    team        = "athena-ai"
    environment = var.environment
    agent       = var.short
  }
}

resource "google_service_account" "agent" {
  project      = var.project_id
  account_id   = local.account_id
  display_name = "Agent ${var.app} (${var.environment})"
  description  = "Runtime identity; recorded on the Control Tower ticket. No model access."
}

resource "google_project_iam_member" "roles" {
  for_each = toset(var.roles)
  project  = var.project_id
  role     = each.value
  member   = local.member
}

# The DEPLOY pipeline deploys the service as this account.
resource "google_service_account_iam_member" "deployers" {
  for_each           = toset(var.deployer_service_accounts)
  service_account_id = google_service_account.agent.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${each.value}"
}

resource "google_secret_manager_secret" "key" {
  project   = var.project_id
  secret_id = local.secret_id
  labels    = local.labels
  replication {
    auto {}
  }
}

resource "google_secret_manager_secret_iam_member" "agent" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.key.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = local.member
}

resource "google_secret_manager_secret_iam_member" "gateway" {
  for_each  = toset(["roles/secretmanager.secretVersionAdder", "roles/secretmanager.secretAccessor"])
  project   = var.project_id
  secret_id = google_secret_manager_secret.key.secret_id
  role      = each.value
  member    = "serviceAccount:${var.gateway_service_account}"
}

# New key on create and when the alias, models, budget or key_version change.
# The old key stays valid in LiteLLM until someone revokes it there.
resource "terraform_data" "litellm_key" {
  count            = var.make_key ? 1 : 0
  triggers_replace = [local.key_alias, local.secret_id, join(",", var.models), var.budget, var.key_version]

  provisioner "local-exec" {
    command = "bash '${abspath("${path.module}/../../../../litellm-keyjob.sh")}' ${var.environment} generate"
    environment = {
      KEY_ALIAS     = local.key_alias
      SECRET        = local.secret_id
      MODELS        = join(",", var.models)
      BUDGET        = tostring(var.budget)
      LITELLM_URL   = var.litellm_url
      ROTATE        = "1"
      PROJECT_ID    = var.project_id
      REGION        = var.region
      RUNTIME_SA    = split("@", var.gateway_service_account)[0]
      VPC_CONNECTOR = var.vpc_connector
    }
  }

  depends_on = [google_secret_manager_secret_iam_member.gateway]
}
