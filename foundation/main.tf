locals {
  labels = {
    team        = "athena-ai"
    environment = var.environment
  }
  apis = concat([
    "aiplatform.googleapis.com",
    "artifactregistry.googleapis.com",
    "cloudasset.googleapis.com",
    "cloudbuild.googleapis.com",
    "cloudscheduler.googleapis.com",
    "cloudtrace.googleapis.com",
    "compute.googleapis.com",
    "eventarc.googleapis.com",
    "iam.googleapis.com",
    "parametermanager.googleapis.com",
    "policytroubleshooter.googleapis.com",
    "pubsub.googleapis.com",
    "run.googleapis.com",
    "secretmanager.googleapis.com",
    "sqladmin.googleapis.com",
    "vpcaccess.googleapis.com",
  ], var.enable_model_armor ? ["modelarmor.googleapis.com"] : [])
  # Gateway secrets only. Values: litellm-db-password here, the master key in
  # gcp-secrets.sh. Agent keys are NOT here: each agent gets its own LiteLLM
  # virtual key and secret from its Terraform root in iac/terraform/agents/
  # (Control Tower stage 8 / 12).
  secrets = toset([
    "litellm-master-key",
    "litellm-db-password",
  ])
  sa_member = "serviceAccount:${google_service_account.runtime.email}"
  eval_buckets = {
    cases   = coalesce(var.eval_cases_bucket, "${var.project_id}-ct-eval-cases")
    results = coalesce(var.eval_results_bucket, "${var.project_id}-ct-eval-results")
  }
}

data "google_project" "this" {}

resource "google_project_service" "apis" {
  for_each           = toset(local.apis)
  service            = each.value
  disable_on_destroy = false
}

# ----- Network ---------------------------------------------------------------

resource "google_compute_network" "vpc" {
  name                    = var.vpc_network
  auto_create_subnetworks = false
  depends_on              = [google_project_service.apis]
}

resource "google_compute_subnetwork" "workload" {
  name                     = "${var.vpc_network}-workload"
  network                  = google_compute_network.vpc.id
  region                   = var.region
  ip_cidr_range            = var.workload_cidr
  private_ip_google_access = true
}

# Private Google Access lets connector traffic reach Google APIs and
# internal-ingress run.app URLs without public egress.
resource "google_compute_subnetwork" "connector" {
  name                     = "${var.vpc_network}-connector"
  network                  = google_compute_network.vpc.id
  region                   = var.region
  ip_cidr_range            = var.connector_cidr
  private_ip_google_access = true
}

resource "google_vpc_access_connector" "connector" {
  name          = var.vpc_connector
  region        = var.region
  machine_type  = "e2-micro"
  min_instances = 2
  max_instances = 3
  subnet {
    name = google_compute_subnetwork.connector.name
  }
}

# ----- Registry and storage --------------------------------------------------

resource "google_artifact_registry_repository" "images" {
  location      = var.region
  repository_id = var.artifact_repo
  format        = "DOCKER"
  description   = "Athena AI Platform images"
  labels        = local.labels
  depends_on    = [google_project_service.apis]
}

resource "google_storage_bucket" "data" {
  name                        = var.gcs_bucket_name
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = var.environment != "prod"
  labels                      = local.labels
}

# ----- Gateway identity ------------------------------------------------------
# Only the LiteLLM gateway may call Vertex AI models. Agents do not run as this
# account: each agent gets its own account with no model access from its
# Terraform root in iac/terraform/agents/ (Control Tower stage 8 / 12).

resource "google_service_account" "runtime" {
  account_id   = var.runtime_sa
  display_name = "Athena LiteLLM gateway runtime (${var.environment})"
}

resource "google_project_iam_member" "runtime_roles" {
  for_each = toset(concat(["roles/aiplatform.user", "roles/cloudsql.client"],
  var.enable_model_armor ? ["roles/modelarmor.user"] : []))
  project = var.project_id
  role    = each.value
  member  = local.sa_member
}

# ----- Secrets ---------------------------------------------------------------

resource "google_secret_manager_secret" "secrets" {
  for_each  = local.secrets
  secret_id = each.value
  labels    = local.labels
  replication {
    auto {}
  }
  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_iam_member" "runtime_access" {
  for_each  = local.secrets
  secret_id = google_secret_manager_secret.secrets[each.value].id
  role      = "roles/secretmanager.secretAccessor"
  member    = local.sa_member
}

# ----- LiteLLM database (pack 08) -------------------------------------------

resource "google_sql_database_instance" "litellm" {
  name                = var.sql_instance
  region              = var.region
  database_version    = "POSTGRES_15"
  deletion_protection = var.sql_deletion_protection

  settings {
    tier              = var.sql_tier
    edition           = "ENTERPRISE"
    availability_type = var.environment == "prod" ? "REGIONAL" : "ZONAL"
    disk_size         = 10
    user_labels       = local.labels

    # Public IP with no authorized networks: only the Cloud SQL connector
    # (IAM + TLS) can connect. Cloud Run uses it via cloudsql-instances.
    ip_configuration {
      ipv4_enabled = true
      ssl_mode     = "ENCRYPTED_ONLY"
    }

    backup_configuration {
      enabled = true
    }
  }
  depends_on = [google_project_service.apis]
}

resource "google_sql_database" "litellm" {
  name     = "litellm"
  instance = google_sql_database_instance.litellm.name
}

resource "random_password" "litellm_db" {
  length  = 32
  special = false
}

resource "google_sql_user" "litellm" {
  name     = "litellm"
  instance = google_sql_database_instance.litellm.name
  password = random_password.litellm_db.result
}

# DATABASE_URL for LiteLLM over the Cloud SQL unix socket. This value is in
# Terraform state; keep the state bucket private.
resource "google_secret_manager_secret_version" "litellm_db_url" {
  secret = google_secret_manager_secret.secrets["litellm-db-password"].id
  secret_data = format(
    "postgresql://%s:%s@localhost/%s?host=/cloudsql/%s",
    google_sql_user.litellm.name,
    random_password.litellm_db.result,
    google_sql_database.litellm.name,
    google_sql_database_instance.litellm.connection_name,
  )
}

# ----- Model Armor (LiteLLM guardrail) -----------------------------------------
# LiteLLM screens every prompt and answer with this template before and after
# the model call. The Control Tower sanity check reads it back before a
# production traffic switch.

resource "google_model_armor_template" "default" {
  count       = var.enable_model_armor ? 1 : 0
  location    = var.model_armor_location
  template_id = var.model_armor_template
  labels      = local.labels

  filter_config {
    rai_settings {
      dynamic "rai_filters" {
        for_each = ["HATE_SPEECH", "HARASSMENT", "SEXUALLY_EXPLICIT", "DANGEROUS"]
        content {
          filter_type      = rai_filters.value
          confidence_level = "MEDIUM_AND_ABOVE"
        }
      }
    }
    pi_and_jailbreak_filter_settings {
      filter_enforcement = "ENABLED"
      confidence_level   = "MEDIUM_AND_ABOVE"
    }
    malicious_uri_filter_settings {
      filter_enforcement = "ENABLED"
    }
    sdp_settings {
      basic_config {
        filter_enforcement = "ENABLED"
      }
    }
  }

  template_metadata {
    log_sanitize_operations = true
    log_template_operations = true
  }

  depends_on = [google_project_service.apis]
}

# ----- Control Tower jobs: eval runner and sanity check -----------------------
# Control Tower starts both Cloud Run jobs; their code ships with Control Tower.
# Here: their accounts, the read access they need, and the eval buckets.

resource "google_service_account" "ct_eval" {
  account_id   = var.ct_eval_sa
  display_name = "Control Tower eval runner"
}

resource "google_service_account" "ct_sanity" {
  account_id   = var.ct_sanity_sa
  display_name = "Control Tower sanity check (read only)"
}

# Read-only: Policy Troubleshooter (no direct model access), Cloud Trace
# (traces arrive), Model Armor (template on), logs (guardrail evidence).
resource "google_project_iam_member" "ct_sanity_roles" {
  for_each = toset(concat([
    "roles/iam.securityReviewer",
    "roles/cloudtrace.user",
    "roles/logging.viewer",
  ], var.enable_model_armor ? ["roles/modelarmor.viewer"] : []))
  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.ct_sanity.email}"
}

resource "google_storage_bucket" "eval" {
  for_each                    = local.eval_buckets
  name                        = each.value
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = var.environment != "prod"
  labels                      = local.labels
  lifecycle_rule {
    condition {
      age = 180
    }
    action {
      type = "Delete"
    }
  }
}

# The BUILD pipeline uploads evals/cases.yaml; the eval runner reads the cases
# and writes the transcripts.
resource "google_storage_bucket_iam_member" "eval_cases_writers" {
  for_each = toset(var.eval_cases_writers)
  bucket   = google_storage_bucket.eval["cases"].name
  role     = "roles/storage.objectUser" # a re-run of the same commit overwrites its cases file
  member   = "serviceAccount:${each.value}"
}

resource "google_storage_bucket_iam_member" "ct_eval_cases" {
  bucket = google_storage_bucket.eval["cases"].name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${google_service_account.ct_eval.email}"
}

resource "google_storage_bucket_iam_member" "ct_eval_results" {
  bucket = google_storage_bucket.eval["results"].name
  role   = "roles/storage.objectCreator"
  member = "serviceAccount:${google_service_account.ct_eval.email}"
}
