#!/usr/bin/env bash
# Make or test one LiteLLM virtual key INSIDE the VPC. The Terraform module
# modules/agent-identity calls it (local-exec) after it creates the agent's key
# secret, and passes every setting below.
#
#   litellm-keyjob.sh generate|test
#
# Settings (environment):
#   KEY_ALIAS     LiteLLM key alias (for example ofin-dev)                 required
#   SECRET        Secret Manager secret that receives the key              required
#   MODELS        comma list of models the key may call                    required
#   BUDGET        USD per 30 days (default 50)
#   LITELLM_URL   gateway base URL                                         required
#   ROTATE=1      issue a new key even when the secret already has one
#   PROJECT_ID, REGION    where the key job runs                         required
#   RUNTIME_SA            gateway account name (before the @)             required
#   VPC_CONNECTOR         VPC connector of the key job                    required
#   DRY_RUN=1     print the gcloud commands
#
# The Cloud Run job athena-litellm-keyjob runs as the gateway account (which
# holds the master key), calls /key/generate and writes the key straight into
# Secret Manager. The master key and the agent key never reach this machine,
# the Terraform state or the logs.
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "===> $*"; }

[[ $# -eq 1 ]] || die "usage: litellm-keyjob.sh generate|test"
ACTION="$1"
[[ -n "${PROJECT_ID:-}" && -n "${REGION:-}" && -n "${RUNTIME_SA:-}" && -n "${VPC_CONNECTOR:-}" ]] \
  || die "PROJECT_ID, REGION, RUNTIME_SA and VPC_CONNECTOR are required"
[[ "${ACTION}" == generate || "${ACTION}" == test ]] || die "action must be generate or test"
[[ -n "${KEY_ALIAS:-}" && -n "${SECRET:-}" && -n "${MODELS:-}" && -n "${LITELLM_URL:-}" ]] \
  || die "KEY_ALIAS, SECRET, MODELS and LITELLM_URL are required"
BUDGET="${BUDGET:-50}"; ROTATE="${ROTATE:-0}"
[[ "${BUDGET}" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "BUDGET must be a number"
KEYJOB=athena-litellm-keyjob
GATEWAY_SA="${RUNTIME_SA}@${PROJECT_ID}.iam.gserviceaccount.com"
G=(--project="${PROJECT_ID}" --region="${REGION}" --quiet)

run() { if [[ "${DRY_RUN:-0}" == "1" ]]; then echo "   + $*"; else "$@"; fi; }

# The job script runs in the google-cloud-cli:alpine image (bash, curl, python).
read -r -d '' JOB_SCRIPT <<'JOB' || true
set -euo pipefail
PY="$(gcloud info --format='value(basic.python_location)' 2>/dev/null || true)"; PY="${PY:-python3}"
api() { curl -sS -X "$1" "${LITELLM_URL%/}$2" -H "Authorization: Bearer $3" -H 'Content-Type: application/json' ${4:+--data-binary "$4"}; }
has_key() { gcloud secrets versions access latest --secret="$SECRET" --project="$PROJECT" >/dev/null 2>&1; }
case "$ACTION" in
  generate)
    if has_key && [[ "$ROTATE" != 1 ]]; then echo "key for $KEY_ALIAS already in $SECRET; unchanged"; exit 0; fi
    body=$("$PY" -c 'import json,os;print(json.dumps({"key_alias":os.environ["KEY_ALIAS"],"models":os.environ["MODELS"].split(":"),"max_budget":float(os.environ["BUDGET"]),"budget_duration":"30d","metadata":{"agent":os.environ["KEY_ALIAS"],"managed_by":"terraform"}}))')
    resp=$(api POST /key/generate "$LITELLM_MASTER_KEY" "$body")
    key=$("$PY" -c 'import json,sys;print(json.load(sys.stdin)["key"])' <<<"$resp") || { echo "LiteLLM refused: $(head -c 300 <<<"$resp")"; exit 1; }
    printf '%s' "$key" | gcloud secrets versions add "$SECRET" --project="$PROJECT" --data-file=- >/dev/null
    echo "key for $KEY_ALIAS created (models ${MODELS//:/,}, budget \$$BUDGET / 30d) and stored in $SECRET"
    ;;
  test)
    key=$(gcloud secrets versions access latest --secret="$SECRET" --project="$PROJECT")
    model=${MODELS%%:*}
    body=$("$PY" -c 'import json,sys;print(json.dumps({"model":sys.argv[1],"messages":[{"role":"user","content":"Reply with exactly: gateway ok"}]}))' "$model")
    resp=$(api POST /v1/chat/completions "$key" "$body")
    "$PY" -c 'import json,sys;d=json.load(sys.stdin);print("TEST reply from", d["model"], ":", d["choices"][0]["message"]["content"].strip())' <<<"$resp" || { echo "TEST failed: $(head -c 300 <<<"$resp")"; exit 1; }
    info=$(curl -sS "${LITELLM_URL%/}/key/info" -H "Authorization: Bearer $key")
    "$PY" -c 'import json,sys;i=json.load(sys.stdin)["info"];print("TEST key", i.get("key_alias"), "models", i.get("models"), "spend", i.get("spend"), "of", i.get("max_budget"))' <<<"$info" || true
    ;;
  *) echo "unknown ACTION $ACTION"; exit 2 ;;
esac
JOB
SCRIPT_B64="$(printf '%s' "${JOB_SCRIPT}" | base64 | tr -d '\n')"

log "LiteLLM key ${KEY_ALIAS} (${ACTION}) via ${KEYJOB}"
run gcloud run jobs deploy "${KEYJOB}" "${G[@]}" \
  --image=gcr.io/google.com/cloudsdktool/google-cloud-cli:alpine \
  --service-account="${GATEWAY_SA}" --vpc-connector="${VPC_CONNECTOR}" --vpc-egress=all-traffic \
  --set-secrets=LITELLM_MASTER_KEY=litellm-master-key:latest \
  --set-env-vars="SCRIPT_B64=${SCRIPT_B64}" \
  --command=bash --args=-c,'echo "$SCRIPT_B64" | base64 -d | bash' \
  --max-retries=0 --task-timeout=300 --labels=team=athena-ai
if [[ "${DRY_RUN:-0}" == "1" ]]; then
  run gcloud run jobs execute "${KEYJOB}" "${G[@]}" --wait "--update-env-vars=ACTION=${ACTION},KEY_ALIAS=${KEY_ALIAS},..."
  exit 0
fi
EXEC="$(gcloud run jobs execute "${KEYJOB}" "${G[@]}" --wait --format='value(metadata.name)' \
  --update-env-vars="^##^ACTION=${ACTION}##KEY_ALIAS=${KEY_ALIAS}##MODELS=${MODELS//,/:}##BUDGET=${BUDGET}##SECRET=${SECRET}##PROJECT=${PROJECT_ID}##LITELLM_URL=${LITELLM_URL}##ROTATE=${ROTATE}")" \
  || FAILED=1
sleep 5
gcloud logging read "resource.type=cloud_run_job AND resource.labels.job_name=${KEYJOB} AND labels.\"run.googleapis.com/execution_name\"=\"${EXEC:-none}\" AND textPayload:*" \
  --project="${PROJECT_ID}" --freshness=15m --order=asc --format='value(textPayload)' 2>/dev/null | sed 's/^/     job: /'
[[ "${FAILED:-0}" == 0 ]] || die "job ${KEYJOB} (${ACTION}) failed; see the Cloud Run job logs"
