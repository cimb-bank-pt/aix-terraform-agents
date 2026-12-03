# Ofin (aix-agent-financial-advisor), production identity: Control Tower stage 12.
# The Platform Engineer owns this file. PR -> terraform plan (posted on the PR);
# merge -> plan -> "Apply" in Jenkins -> apply -> manifest + values to Control Tower
# (Jenkinsfile).
# POC: production uses the same project and LiteLLM gateway as staging; at the
# bank, production is its own project.
terraform {
  required_version = ">= 1.5"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
  }

  # Partial config; the Jenkinsfile passes the bucket and prefix agents/ofin/prod.
  backend "gcs" {}
}

provider "google" {
  project = "devx-cimb-ct-poc"
  region  = "asia-southeast2"
}

module "agent" {
  source = "../../../modules/agent-identity"

  project_id  = "devx-cimb-ct-poc"
  region      = "asia-southeast2"
  environment = "prod"
  short       = "ofin"
  app         = "aix-agent-financial-advisor"

  roles  = ["roles/cloudtrace.agent"]
  models = ["gemini-3.5-flash-sg"]
  budget = 200

  gateway_service_account   = "sa-athena-litellm-dev@devx-cimb-ct-poc.iam.gserviceaccount.com"
  litellm_url               = "https://aix-infra-litellm-66036035638.asia-southeast2.run.app"
  vpc_connector             = "athena-connector"
  deployer_service_accounts = ["ct-deploy-prod@devx-cimb-ct-poc.iam.gserviceaccount.com"]
}

output "app" {
  value = module.agent.app
}

output "ct_record" {
  value = module.agent.ct_record
}
