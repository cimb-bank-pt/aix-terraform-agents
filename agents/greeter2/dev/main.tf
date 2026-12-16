# Greeter 2 (aix-agent-greeter2), staging identity: Control Tower stage 8 (CT-8).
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

  # Partial config; the Jenkinsfile passes the bucket and prefix agents/greeter2/dev.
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
  environment = "dev"
  short       = "greeter2"
  app         = "aix-agent-greeter2"

  roles  = ["roles/cloudtrace.agent"]
  models = ["gemini-3.5-flash-sg"]
  budget = 60

  # New platform (15 Dec 2026): gateway ct-litellm, key job in ct-subnet (Direct VPC egress).
  # key_version 2 = a new key in ct-litellm (the old key exists only in aix-infra-litellm).
  key_version               = 2
  gateway_service_account   = "sa-athena-litellm-dev@devx-cimb-ct-poc.iam.gserviceaccount.com"
  litellm_url               = "https://ct-litellm-66036035638.asia-southeast2.run.app"
  vpc_network               = "ct-vpc"
  vpc_subnet                = "ct-subnet"
  deployer_service_accounts = ["ct-deploy-stg@devx-cimb-ct-poc.iam.gserviceaccount.com"]
}

output "app" {
  value = module.agent.app
}

output "ct_record" {
  value = module.agent.ct_record
}
