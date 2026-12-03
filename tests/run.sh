#!/usr/bin/env bash
# Checks without Jenkins or the cloud:
#   terraform fmt + validate of every agent root (no backend)
#   bash syntax of scripts/
#   the Jenkinsfile with fake Jenkins steps (Java 17 + groovy-all-2.4.21.jar, GROOVY_JAR=<path>)
set -euo pipefail
cd "$(dirname "$0")/.."
terraform fmt -check -recursive -diff agents modules foundation
for root in agents/*/*; do
  (cd "${root}" && terraform init -backend=false -input=false -no-color >/dev/null && terraform validate -no-color >/dev/null) \
    && echo "ok    terraform validate ${root}"
done
bash -n scripts/*.sh && echo "ok    bash -n scripts"
uv run --quiet --no-project --with pytest pytest -q tests/test_keyjob.py
: "${GROOVY_JAR:?set GROOVY_JAR to groovy-all-2.4.21.jar}"
"${JAVA:-java}" -cp "${GROOVY_JAR}" groovy.ui.GroovyMain tests/JenkinsfileFlowTest.groovy . 2>&1 | grep -v '^WARNING'
