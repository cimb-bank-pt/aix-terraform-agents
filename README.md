# aix-terraform-agents

Terraform for each Athena agent's runtime identity, one root per agent and environment.
The Platform Engineer owns this repository. Same role as the bank's `aix-terraform-gcp-iam-sa`,
with the Control Tower steps added (stage 8 = staging identity, stage 12 = production identity).

## Layout
| Path | What it is |
|---|---|
| `Jenkinsfile` | the pipeline (bank structure, GitHub webhook) |
| `agents/<agent>/<env>/main.tf` | one root: the agent's roles, models, budget; state prefix `agents/<agent>/<env>` |
| `modules/agent-identity/` | account `agt-<short>-<env>`, project roles, key secret `litellm-key-<short>-<env>`, deployer `actAs`, LiteLLM key |
| `scripts/litellm-keyjob.sh` | makes, updates, rotates or revokes the LiteLLM key inside the VPC (Cloud Run job as the gateway account); the module calls it. Network: the old connector (`vpc_connector`, job `athena-litellm-keyjob`) or the new platform network (`vpc_network` + `vpc_subnet`, Direct VPC egress, job `ct-litellm-keyjob`, gateway `ct-litellm`) |
| `foundation/` | day-0 platform (VPC, gateway secrets). Not run by the pipeline |
| `tests/` | `run.sh`: terraform fmt/validate, bash syntax, key job vs a fake LiteLLM (`test_keyjob.py`), Jenkinsfile flow test |

## Pipeline
```
PR to main  ──GitHub webhook──▶ relay ──▶ Jenkins (Jenkinsfile, agent athena-iac-nonprod = ct-iac)
  for each changed root (a change under modules/ = every root):
    terraform init (state agents/<agent>/<env>) → terraform plan → plan as a PR comment

merge to main ──▶ Jenkins
  for each changed root:
    terraform init → terraform plan            (no changes: stop here, no Apply click)
    → Jenkins waits for a person to click "Apply" (no click within 60 minutes: nothing applied)
    → terraform apply of that saved plan
        account + roles + key secret; the key job keeps the agent's LiteLLM key right:
          first key -> new key in the secret; budget/models change -> same key updated in place;
          key_version + 1 -> rotation (old key deleted, new key; deploy the agent again)
    → athena set-identity      account + key secret into <app>/service.yaml of cloudrun-athena-<env>,
                               committed to main with [skip ci] (the deploy pipeline ignores it)
    → athena report-environment  only when ct_record changed → Control Tower: a proposal on the
                               ticket that the Platform Engineer confirms ("Use Terraform values")

manual run, parameter ROOTS="agents/ofin/prod"  → plan + Apply for those roots only (a retry)
```

## What Jenkins needs
- Agent `athena-iac-nonprod`: runs as `ct-iac`; has terraform, gcloud, git, bash, uv.
  **Not created yet.** ct-iac may create agent accounts, roles and secrets, run the key job as
  the gateway account, and send environment records. Today it applies dev and prod roots.
- Plugins: as for jenkins-ai-platform, plus Pipeline Utility Steps (`findFiles`) and Pipeline:
  Input Step.
- Credential `github-token` (username with password, see jenkins-ai-platform). It must be
  allowed to push to main of the config repos (the `[skip ci]` identity commit).
- Pipeline job with Script Path `Jenkinsfile` from this repository. GitHub webhook on this repo:
  events "push" and "pull request", URL `<relay>/generic-webhook-trigger/invoke?token=<job name>`.

## Changes against the bank's Jenkinsfile
| Bank | Here | Why |
|---|---|---|
| Bitbucket push / PR-merged events | GitHub push + pull_request events | the code host is GitHub |
| a change is an `envs/<env>.tfvars` file | a change is a root `agents/<agent>/<env>/`; `modules/` = all | one root per agent and environment |
| `scripts/init-, plan-, apply-<env>.sh` | `terraform init/plan/apply` in the Jenkinsfile | one backend setting is the only difference between roots |
| plan only after the merge | plan on the PR too (as a comment) | the reviewer sees the plan before the merge |
| apply runs a new plan | apply of the saved plan | what is applied is what the person approved |
| `input` with no limit | `input` within 60 minutes, optional approver list | a forgotten run does not hold the agent |
| nothing after apply | `athena set-identity`, `athena report-environment` | the manifest and Control Tower get the Terraform values |
| webhook may name any repository | only `GIT_CLONE_URL` | a webhook must not choose what is applied |

## Known gaps
- The PR plan runs as `ct-iac`, so code in a PR runs with ct-iac's rights during `plan`
  (the old Cloud Build trigger did the same). A read-only plan account is safer.
- A removed root is not destroyed by the pipeline. When a root is destroyed (by hand), the
  resource `litellm_key_revoke` deletes the agent's key in LiteLLM first (fixed 3 Dec, F1).
- Fixed 3 Dec (F5): a budget change used to fail ("key alias already exists"); the key job now
  updates the key in place.
- `foundation/` is applied by hand.

## Local checks
```bash
JAVA=/opt/homebrew/opt/openjdk@17/bin/java GROOVY_JAR=<path>/groovy-all-2.4.21.jar tests/run.sh
```
