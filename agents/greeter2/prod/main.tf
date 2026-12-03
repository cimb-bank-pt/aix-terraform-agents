# Greeter 2 (aix-agent-greeter2), production identity: Control Tower stage 12 (CT-8).
# The Platform Engineer owns this file. PR -> terraform plan (posted on the PR);
# merge -> plan -> "Apply" in Jenkins -> apply -> manifest + values to Control Tower
# (Jenkinsfile).
terraform {
  required_version = ">= 1.5"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
  }

  # Partial config; the Jenkinsfile passes the bucket and prefix agents/greeter2/prod.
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
  short       = "greeter2"
  app         = "aix-agent-greeter2"

  roles  = ["roles/cloudtrace.agent"]
  models = ["gemini-3.5-flash-sg"]
  budget = 500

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
