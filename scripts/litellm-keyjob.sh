#!/usr/bin/env bash
# Make or test one LiteLLM virtual key INSIDE the VPC. The Terraform module
# modules/agent-identity calls it (local-exec) after it creates the agent's key
# secret, and passes every setting below.
#
#   litellm-keyjob.sh generate|test|revoke
#
#   revoke   delete the agent's key in LiteLLM (the key in the secret, and any key with the
#            alias). The module runs it when the identity is destroyed (finding F1).
#
# Settings (environment):
#   KEY_ALIAS     LiteLLM key alias (for example ofin-dev)                 required
#   SECRET        Secret Manager secret that receives the key              required
#   MODELS        comma list of models the key may call                    required
#   BUDGET        USD per 30 days (default 50)
#   LITELLM_URL   gateway base URL                                         required
#   ROTATE=1      act even when the secret already has a key: update it in place, or rotate it
#                 when KEY_VERSION is new (Terraform always sets ROTATE=1)
#   KEY_VERSION   the module's key_version (default 1); a new value means rotation
#   PROJECT_ID, REGION    where the key job runs                         required
#   RUNTIME_SA            gateway account name (before the @)             required
#   VPC_CONNECTOR         VPC connector of the key job                    required, or:
#   VPC_NETWORK + VPC_SUBNET   Direct VPC egress of the key job (new platform network, no connector)
#   KEYJOB                name of the Cloud Run job (default athena-litellm-keyjob)
#   DRY_RUN=1     print the gcloud commands
#
# The Cloud Run job athena-litellm-keyjob runs as the gateway account (which
# holds the master key), calls /key/generate and writes the key straight into
# Secret Manager. The master key and the agent key never reach this machine,
# the Terraform state or the logs.
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "===> $*"; }

[[ $# -eq 1 ]] || die "usage: litellm-keyjob.sh generate|test|revoke"
ACTION="$1"
[[ -n "${PROJECT_ID:-}" && -n "${REGION:-}" && -n "${RUNTIME_SA:-}" ]] \
  || die "PROJECT_ID, REGION and RUNTIME_SA are required"
if [[ -n "${VPC_NETWORK:-}" && -n "${VPC_SUBNET:-}" ]]; then
  NET_FLAGS=(--network="${VPC_NETWORK}" --subnet="${VPC_SUBNET}")
elif [[ -n "${VPC_CONNECTOR:-}" ]]; then
  NET_FLAGS=(--vpc-connector="${VPC_CONNECTOR}")
else
  die "set VPC_CONNECTOR, or VPC_NETWORK and VPC_SUBNET"
fi
[[ "${ACTION}" =~ ^(generate|test|revoke)$ ]] || die "action must be generate, test or revoke"
[[ -n "${KEY_ALIAS:-}" && -n "${SECRET:-}" && -n "${LITELLM_URL:-}" ]] \
  || die "KEY_ALIAS, SECRET and LITELLM_URL are required"
[[ "${ACTION}" == revoke || -n "${MODELS:-}" ]] || die "MODELS is required for ${ACTION}"
MODELS="${MODELS:-none}"
BUDGET="${BUDGET:-50}"; ROTATE="${ROTATE:-0}"; KEY_VERSION="${KEY_VERSION:-1}"
[[ "${BUDGET}" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "BUDGET must be a number"
KEYJOB="${KEYJOB:-athena-litellm-keyjob}"
GATEWAY_SA="${RUNTIME_SA}@${PROJECT_ID}.iam.gserviceaccount.com"
G=(--project="${PROJECT_ID}" --region="${REGION}" --quiet)

run() { if [[ "${DRY_RUN:-0}" == "1" ]]; then echo "   + $*"; else "$@"; fi; }

# The job script runs in the google-cloud-cli:alpine image (bash, curl, python).
read -r -d '' JOB_SCRIPT <<'JOB' || true
set -euo pipefail
PY="$(gcloud info --format='value(basic.python_location)' 2>/dev/null || true)"; PY="${PY:-python3}"
api() { curl -sS -X "$1" "${LITELLM_URL%/}$2" -H "Authorization: Bearer $3" -H 'Content-Type: application/json' ${4:+--data-binary "$4"}; }
case "$ACTION" in
  generate)
    # Make sure the secret holds a working key with this alias, models and budget.
    #   no key yet                    -> new key, stored in the secret
    #   key known, same key_version   -> /key/update in place (budget, models): the key value stays,
    #                                    so the agent needs no restart and no old key is left behind
    #   key known, new key_version    -> rotation: delete the old key, make a new one
    #                                    (deploy the agent again so it reads the new key)
    #   alias held by a key that is not in the secret -> delete that orphan key, then make a new one
    "$PY" - <<'PY'
import json, os, subprocess, sys, urllib.error, urllib.parse, urllib.request

url, master = os.environ["LITELLM_URL"].rstrip("/"), os.environ["LITELLM_MASTER_KEY"]
alias, secret, project = os.environ["KEY_ALIAS"], os.environ["SECRET"], os.environ["PROJECT"]
models, budget = os.environ["MODELS"].split(":"), float(os.environ["BUDGET"])
version, rotate = os.environ.get("KEY_VERSION", "1"), os.environ.get("ROTATE", "0") == "1"
meta = {"agent": alias, "managed_by": "terraform", "key_version": version}
limits = {"models": models, "max_budget": budget, "budget_duration": "30d", "metadata": meta}
said = f"models {','.join(models)}, budget ${budget:g} / 30d"

def api(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url + path, data=data, method=method, headers={
        "Authorization": f"Bearer {master}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"{}")
        except ValueError:
            return e.code, {}

def gcloud(*args, stdin=None):
    return subprocess.run(["gcloud", *args, f"--project={project}"], input=stdin,
                          capture_output=True, text=True)

def make_key():
    body = {"key_alias": alias, **limits}
    code, resp = api("POST", "/key/generate", body)
    if code == 400 and "already exists" in json.dumps(resp):
        api("POST", "/key/delete", {"key_aliases": [alias]})
        print(f"an old key with alias {alias} (not in {secret}) was deleted")
        code, resp = api("POST", "/key/generate", body)
    if "key" not in resp:
        sys.exit(f"LiteLLM refused: {json.dumps(resp)[:300]}")
    if gcloud("secrets", "versions", "add", secret, "--data-file=-", stdin=resp["key"]).returncode:
        sys.exit(f"could not store the key in {secret}")
    print(f"key for {alias} created ({said}) and stored in {secret}")

got = gcloud("secrets", "versions", "access", "latest", f"--secret={secret}")
old = got.stdout.strip() if got.returncode == 0 else ""
if old and not rotate:
    print(f"key for {alias} already in {secret}; unchanged")
    sys.exit(0)
if old:
    code, info = api("GET", "/key/info?key=" + urllib.parse.quote(old, safe=""))
    if code == 200 and isinstance(info.get("info"), dict):
        have = str((info["info"].get("metadata") or {}).get("key_version", "1"))
        if have == version:
            code, resp = api("POST", "/key/update", {"key": old, **limits})
            if code != 200:
                sys.exit(f"LiteLLM refused the update: {json.dumps(resp)[:300]}")
            print(f"key for {alias} updated in place ({said}); the key value is unchanged")
            sys.exit(0)
        api("POST", "/key/delete", {"keys": [old]})
        print(f"rotation to key_version {version}: the old key of {alias} is deleted; "
              "deploy the agent again so that it reads the new key")
make_key()
PY
    ;;
  revoke)
    "$PY" - <<'PY'
import json, os, subprocess, urllib.error, urllib.request

url, master = os.environ["LITELLM_URL"].rstrip("/"), os.environ["LITELLM_MASTER_KEY"]
alias, secret, project = os.environ["KEY_ALIAS"], os.environ["SECRET"], os.environ["PROJECT"]

def delete(body):
    req = urllib.request.Request(url + "/key/delete", data=json.dumps(body).encode(), method="POST",
                                 headers={"Authorization": f"Bearer {master}",
                                          "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return len(json.loads(r.read() or b"{}").get("deleted_keys") or [])
    except urllib.error.HTTPError:
        return 0  # nothing to delete

got = subprocess.run(["gcloud", "secrets", "versions", "access", "latest", f"--secret={secret}",
                      f"--project={project}"], capture_output=True, text=True)
key = got.stdout.strip() if got.returncode == 0 else ""
gone = (delete({"keys": [key]}) if key else 0) + delete({"key_aliases": [alias]})
print(f"key(s) of {alias} revoked in LiteLLM: {gone}" if gone else f"no key of {alias} in LiteLLM")
PY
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
  --service-account="${GATEWAY_SA}" "${NET_FLAGS[@]}" --vpc-egress=all-traffic \
  --set-secrets=LITELLM_MASTER_KEY=litellm-master-key:latest \
  --set-env-vars="SCRIPT_B64=${SCRIPT_B64}" \
  --command=bash --args=-c,'echo "$SCRIPT_B64" | base64 -d | bash' \
  --max-retries=0 --task-timeout=300 --labels=team=athena-ai
if [[ "${DRY_RUN:-0}" == "1" ]]; then
  run gcloud run jobs execute "${KEYJOB}" "${G[@]}" --wait "--update-env-vars=ACTION=${ACTION},KEY_ALIAS=${KEY_ALIAS},..."
  exit 0
fi
EXEC="$(gcloud run jobs execute "${KEYJOB}" "${G[@]}" --wait --format='value(metadata.name)' \
  --update-env-vars="^##^ACTION=${ACTION}##KEY_ALIAS=${KEY_ALIAS}##MODELS=${MODELS//,/:}##BUDGET=${BUDGET}##SECRET=${SECRET}##PROJECT=${PROJECT_ID}##LITELLM_URL=${LITELLM_URL}##ROTATE=${ROTATE}##KEY_VERSION=${KEY_VERSION}")" \
  || FAILED=1
sleep 5
# The job's own lines, through the log view athena-keyjob (only this job's logs) on the project's
# log bucket ct-default (the _Default sink writes there, in the region): the pipeline account
# ct-iac may read that view and no other log (jenkins-ci-setup/scripts/cloud-setup.sh step 5).
gcloud logging read "resource.type=cloud_run_job AND resource.labels.job_name=${KEYJOB} AND labels.\"run.googleapis.com/execution_name\"=\"${EXEC:-none}\" AND textPayload:*" \
  --project="${PROJECT_ID}" --bucket="${KEYJOB_LOG_BUCKET:-ct-default}" --location="${KEYJOB_LOG_LOCATION:-${REGION}}" \
  --view="${KEYJOB_LOG_VIEW:-athena-keyjob}" \
  --freshness=15m --order=asc --format='value(textPayload)' 2>/dev/null | sed 's/^/     job: /'
[[ "${FAILED:-0}" == 0 ]] || die "job ${KEYJOB} (${ACTION}) failed; see the Cloud Run job logs"
