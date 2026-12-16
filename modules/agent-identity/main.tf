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

# Where the key job runs: the new platform network (vpc_network + vpc_subnet, Direct VPC egress,
# job keyjob_name) or the old Serverless VPC Access connector. Only the settings in use are passed,
# so a root that stays on the connector keeps the same revoke input (no plan change).
locals {
  keyjob_network = var.vpc_network != "" ? tomap({
    VPC_NETWORK = var.vpc_network
    VPC_SUBNET  = var.vpc_subnet
    KEYJOB      = var.keyjob_name
    }) : tomap({
    VPC_CONNECTOR = var.vpc_connector
  })
}

# Runs on create and when the alias, models, budget or key_version change. The key job then
# updates the existing key in place (models, budget: same key value), or rotates it when
# key_version changes (old key deleted, new key in the secret; deploy the agent again).
resource "terraform_data" "litellm_key" {
  count            = var.make_key ? 1 : 0
  triggers_replace = [local.key_alias, local.secret_id, join(",", var.models), var.budget, var.key_version]

  provisioner "local-exec" {
    command = "bash '${abspath("${path.module}/../../scripts/litellm-keyjob.sh")}' generate"
    environment = merge({
      KEY_ALIAS   = local.key_alias
      SECRET      = local.secret_id
      MODELS      = join(",", var.models)
      BUDGET      = tostring(var.budget)
      LITELLM_URL = var.litellm_url
      ROTATE      = "1"
      KEY_VERSION = tostring(var.key_version)
      PROJECT_ID  = var.project_id
      REGION      = var.region
      RUNTIME_SA  = split("@", var.gateway_service_account)[0]
    }, local.keyjob_network)
  }

  depends_on = [google_secret_manager_secret_iam_member.gateway]
}

# Revokes the agent's LiteLLM key when this identity is destroyed (finding F1: a destroy left the
# key valid in LiteLLM). It is a separate resource on purpose: litellm_key is replaced on every
# budget or model change, and a destroy-time step there would revoke the key the agent uses.
# Changes of `input` update it in place; only a destroy of the identity runs the step.
resource "terraform_data" "litellm_key_revoke" {
  count = var.make_key ? 1 : 0
  input = merge({
    KEY_ALIAS   = local.key_alias
    SECRET      = local.secret_id
    LITELLM_URL = var.litellm_url
    PROJECT_ID  = var.project_id
    REGION      = var.region
    RUNTIME_SA  = split("@", var.gateway_service_account)[0]
  }, local.keyjob_network)

  provisioner "local-exec" {
    when        = destroy
    command     = "bash '${abspath("${path.module}/../../scripts/litellm-keyjob.sh")}' revoke"
    environment = self.input
  }

  # Destroyed before the secret and the gateway's access to it: the job reads the key first.
  depends_on = [google_secret_manager_secret_iam_member.gateway]
}

