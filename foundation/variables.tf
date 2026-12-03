variable "project_id" {
  description = "GCP project for the Athena environment."
  type        = string
}

variable "region" {
  description = "Main region (Cloud Run, Cloud SQL, connector, registry)."
  type        = string
  default     = "asia-southeast2"
}

variable "environment" {
  description = "dev, uat, or prod."
  type        = string
  default     = "dev"
}

variable "vpc_network" {
  description = "VPC network name."
  type        = string
  default     = "athena-vpc"
}

variable "vpc_connector" {
  description = "Serverless VPC Access connector name (used in the manifests)."
  type        = string
  default     = "athena-connector"
}

variable "connector_cidr" {
  description = "/28 range for the connector subnet."
  type        = string
  default     = "10.8.0.0/28"
}

variable "workload_cidr" {
  description = "Range for the general workload subnet."
  type        = string
  default     = "10.10.0.0/24"
}

variable "sql_instance" {
  description = "Cloud SQL PostgreSQL instance for LiteLLM."
  type        = string
  default     = "athena-litellm-pg"
}

variable "sql_tier" {
  description = "Cloud SQL machine tier."
  type        = string
  default     = "db-f1-micro"
}

variable "sql_deletion_protection" {
  description = "Block deletion of the Cloud SQL instance."
  type        = bool
  default     = false
}

variable "gcs_bucket_name" {
  description = "Bucket for rag-docs/, sessions/, artifacts/."
  type        = string
}

variable "artifact_repo" {
  description = "Artifact Registry Docker repository."
  type        = string
  default     = "athena-docker-repo"
}

variable "runtime_sa" {
  description = "Account ID of the LiteLLM gateway runtime service account (the only one with model access)."
  type        = string
  default     = "sa-athena-litellm-dev"
}

variable "enable_model_armor" {
  description = "Create the Model Armor template and grants (off until the LiteLLM guardrail is turned on)."
  type        = bool
  default     = false
}

variable "model_armor_location" {
  description = "Model Armor region (the models run in asia-southeast1)."
  type        = string
  default     = "asia-southeast1"
}

variable "model_armor_template" {
  description = "Model Armor template id used by the LiteLLM guardrail."
  type        = string
  default     = "athena-model-armor"
}

variable "ct_eval_sa" {
  description = "Account ID of the Control Tower eval runner job."
  type        = string
  default     = "ct-eval"
}

variable "ct_sanity_sa" {
  description = "Account ID of the Control Tower sanity check job (read only)."
  type        = string
  default     = "ct-sanity"
}

variable "eval_cases_bucket" {
  description = "Bucket for the developers' eval cases. Empty = <project>-ct-eval-cases."
  type        = string
  default     = ""
}

variable "eval_results_bucket" {
  description = "Bucket for the eval transcripts. Empty = <project>-ct-eval-results."
  type        = string
  default     = ""
}

variable "eval_cases_writers" {
  description = "Accounts that upload eval cases (the BUILD pipeline account)."
  type        = list(string)
  default     = []
}
