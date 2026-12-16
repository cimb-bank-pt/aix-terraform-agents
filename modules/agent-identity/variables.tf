variable "project_id" {
  description = "Project the agent runs in."
  type        = string
}

variable "region" {
  description = "Region of the LiteLLM key job (Cloud Run)."
  type        = string
}

variable "environment" {
  description = "Athena environment: dev, uat or prod."
  type        = string
  validation {
    condition     = contains(["dev", "uat", "prod"], var.environment)
    error_message = "environment must be dev, uat or prod."
  }
}

variable "short" {
  description = "Short agent name used in resource names (for example ofin)."
  type        = string
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,18}$", var.short))
    error_message = "short must be 2-19 characters: a-z, 0-9, -."
  }
}

variable "app" {
  description = "App folder name in cloudrun-athena-<env>/ (for example aix-agent-financial-advisor)."
  type        = string
}

variable "roles" {
  description = "Project roles of the agent account. Never a model role: agents call models only through LiteLLM."
  type        = list(string)
  default     = ["roles/cloudtrace.agent"]
  validation {
    condition = alltrue([
      for r in var.roles : !can(regex("^roles/(aiplatform|ml)\\.", r)) && !contains(["roles/owner", "roles/editor"], r)
    ])
    error_message = "roles must not include roles/aiplatform.*, roles/ml.*, roles/owner or roles/editor."
  }
}

variable "models" {
  description = "LiteLLM models the agent's key may call."
  type        = list(string)
}

variable "budget" {
  description = "LiteLLM key budget in USD per 30 days."
  type        = number
}

variable "key_version" {
  description = "Raise by one to rotate the LiteLLM key (old key deleted, new key in the secret). A change of models or budget updates the existing key in place."
  type        = number
  default     = 1
}

variable "gateway_service_account" {
  description = "LiteLLM gateway account email (holds the master key, writes the agent key into the secret)."
  type        = string
}

variable "litellm_url" {
  description = "LiteLLM gateway base URL."
  type        = string
}

variable "vpc_connector" {
  description = "Old network: Serverless VPC Access connector of the key job (LiteLLM has internal ingress). Not used when vpc_network is set."
  type        = string
  default     = ""
}

variable "vpc_network" {
  description = "New platform network (aix-terraform-platform): VPC of the key job, Direct VPC egress, no connector. Set it with vpc_subnet."
  type        = string
  default     = ""
}

variable "vpc_subnet" {
  description = "Subnet of the key job when vpc_network is set."
  type        = string
  default     = ""
}

variable "keyjob_name" {
  description = "Cloud Run job of the key job when vpc_network is set (the connector setup uses athena-litellm-keyjob)."
  type        = string
  default     = "ct-litellm-keyjob"
}

variable "deployer_service_accounts" {
  description = "Accounts that deploy the agent's Cloud Run service as this account (the DEPLOY pipeline)."
  type        = list(string)
  default     = []
}

variable "make_key" {
  description = "Run the LiteLLM key job after the secret exists. Set false to plan or test without the gateway."
  type        = bool
  default     = true
}
