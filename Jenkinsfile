@Library('shared-library') _

// Terraform pipeline for the agents' runtime identities (Control Tower stage 8 = staging,
// stage 12 = production). The bank's IaC Jenkinsfile (aix-terraform-gcp-iam-sa), with GitHub
// as the code host and the Control Tower steps added.
//
//   PR to main     terraform plan of each changed root. The plan goes on the PR as a comment.
//   merge to main  terraform plan (a root with no changes stops here)
//                  -> a person clicks "Apply" in Jenkins -> terraform apply of
//                  that saved plan (account, roles, key secret, LiteLLM key via the key job)
//                  -> athena set-identity: account + key secret into <app>/service.yaml of
//                     cloudrun-athena-<env>, committed to main with [skip ci]
//                  -> athena report-environment (only when the values changed): the values to
//                     Control Tower, as a proposal that the Platform Engineer confirms on the ticket
//
// A root is agents/<agent>/<env>/. A change under modules/ changes every root.
// Webhook: GitHub "push" and "pull_request" events -> Cloud Run webhook relay (checks the
// GitHub signature) -> Jenkins Generic Webhook Trigger, URL ?token=<job name>.

properties([
    buildDiscarder(logRotator(daysToKeepStr: '30', numToKeepStr: '50')),
    // One run at a time: an apply waits for its "Apply" click, and the next run waits for it.
    disableConcurrentBuilds(),
    parameters([
        string(name: 'GIT_CLONE_URL', defaultValue: 'https://github.com/rdxtremeity-1/aix-terraform-agents.git', description: 'Git repository URL containing the Terraform code.'),
        string(name: 'GIT_BRANCH', defaultValue: 'main', description: 'Git branch to build/deploy (manual runs).'),
        string(name: 'tfStateBucket', defaultValue: 'devx-cimb-ct-poc-athena-tfstate', description: 'GCS bucket of the Terraform state (prefix agents/<agent>/<env>).'),
        string(name: 'pipelinesRepoUrl', defaultValue: 'https://github.com/rdxtremeity-1/jenkins-ai-platform.git', description: 'Repository of the athena CLI (folder athena-pipeline).'),
        string(name: 'ROOTS', defaultValue: '', description: 'Manual runs only: the roots to plan and apply, space separated (for example agents/ofin/prod), to retry after a failed run. Empty = the roots that the last merge changed.'),
        string(name: 'applyApprovers', defaultValue: '', description: 'Jenkins users or groups who may click "Apply" (comma list). Empty = anyone who may run the job.')
    ]),
    pipelineTriggers([
        GenericTrigger(
            genericVariables: [
                [key: 'ref', value: '$.ref'],
                [key: 'refDeleted', value: '$.deleted'],
                [key: 'prAction', value: '$.action'],
                [key: 'prNumber', value: '$.pull_request.number'],
                [key: 'prBase', value: '$.pull_request.base.ref'],
                [key: 'prHeadSha', value: '$.pull_request.head.sha'],
                [key: 'webhookRepoUrl', value: '$.repository.clone_url']
            ],
            genericHeaderVariables: [
                [key: 'X-GitHub-Event', regexpFilter: '']
            ],
            causeString: 'Triggered by GitHub $x_github_event on $ref$prBase',
            token: env.JOB_NAME,
            printContributedVariables: true,
            printPostContent: false,
            silentResponse: false,
            // A push to main (not a delete), or a PR to main that was opened or got new commits.
            regexpFilterText: '$x_github_event-$refDeleted-$ref-$prAction-$prBase',
            regexpFilterExpression: '^(push-false-refs/heads/main--|pull_request---(opened|synchronize|reopened)-main)$'
        )
    ])
])

// Config repository that gets the identity of an app, per environment.
String configRepoFor(String envName) {
    return [dev: 'https://github.com/rdxtremeity-1/cloudrun-athena-dev.git',
            prod: 'https://github.com/rdxtremeity-1/cloudrun-athena-prod.git'][envName] ?:
        error("No config repository for environment '${envName}'")
}

def setupWorkspace(boolean isPr) {
    def gitUrl = params.GIT_CLONE_URL
    if (env.webhookRepoUrl && env.webhookRepoUrl != gitUrl) {
        error("The webhook names ${env.webhookRepoUrl}; this job runs only ${gitUrl}.")
    }
    deleteDir() // Clean the workspace
    if (isPr) {
        // The PR head, and main to compare with.
        echo "Checking out PR #${env.prNumber} (${env.prHeadSha}) from '${gitUrl}'"
        checkout([$class: 'GitSCM', branches: [[name: env.prHeadSha]], userRemoteConfigs: [[
            url: gitUrl, credentialsId: 'github-token',
            refspec: "+refs/heads/main:refs/remotes/origin/main +refs/pull/${env.prNumber}/head:refs/remotes/origin/pr/${env.prNumber}"
        ]]])
    } else {
        def gitBranch = params.GIT_BRANCH ?: 'main'
        echo "Checking out branch '${gitBranch}' from '${gitUrl}'"
        checkout([$class: 'GitSCM', branches: [[name: gitBranch]], userRemoteConfigs: [[url: gitUrl, credentialsId: 'github-token']]])
    }
    dir('jenkins-ai-platform') {
        checkout([$class: 'GitSCM', branches: [[name: 'main']], userRemoteConfigs: [[url: params.pipelinesRepoUrl, credentialsId: 'github-token']]])
    }
    return sh(returnStdout: true, script: 'git rev-parse HEAD').trim()
}

// The agent roots that the change touches. A removed root is skipped: the pipeline never
// destroys an identity.
List changedRoots(boolean isPr) {
    if (!isPr && params.ROOTS?.trim() && !env.x_github_event) {
        echo "Roots given by hand: ${params.ROOTS.trim()}"
        return params.ROOTS.trim().split(/\s+/).collect { it.replaceAll('/+$', '') }
                    .findAll { it ==~ /agents\/[^\/]+\/[^\/]+/ && fileExists("${it}/main.tf") }.unique().sort()
    }
    def range = isPr ? 'origin/main...HEAD' : 'HEAD^ HEAD'
    def changedFiles = sh(returnStdout: true, script: "git diff --name-only ${range}").trim().split('\n')
    echo "--- Changed Files ---\n${changedFiles.join('\n')}\n---------------------"
    def roots
    if (changedFiles.any { it.startsWith('modules/') }) {
        echo "A module changed: every agent root is planned."
        roots = findFiles(glob: 'agents/*/*/main.tf').collect { it.path - '/main.tf' }
    } else {
        roots = changedFiles.findAll { it ==~ /agents\/[^\/]+\/[^\/]+\/.+/ }
                            .collect { it.split('/')[0..2].join('/') }
    }
    return roots.unique().sort().findAll { fileExists("${it}/main.tf") }
}

// Plans one root and returns true when the plan has changes
// (terraform plan -detailed-exitcode: 0 = no changes, 2 = changes, anything else = error).
boolean planRoot(String root) {
    def parts = root.split('/')  // agents/<agent>/<env>
    def agent = parts[1]
    def envName = parts[2]
    dir(root) {
        echo ">> Terraform Init"
        sh "terraform init -input=false -no-color -backend-config=bucket=${params.tfStateBucket} " +
           "-backend-config=prefix=agents/${agent}/${envName}"
        echo ">> Terraform Plan"
        def code = sh(returnStatus: true,
                      script: 'terraform plan -input=false -no-color -lock-timeout=5m -detailed-exitcode -out=tfplan')
        if (code != 0 && code != 2) {
            error("terraform plan failed in ${root} (exit code ${code})")
        }
        sh 'terraform show -no-color tfplan > plan.txt'
        return code == 2
    }
}

def commentPlan(String root) {
    def plan = readFile("${root}/plan.txt")
    if (plan.length() > 58000) {
        plan = '... (start cut)\n' + plan.substring(plan.length() - 58000)
    }
    githubPrComment(repoUrl: params.GIT_CLONE_URL, number: env.prNumber,
                    body: "### terraform plan: `${root}`\n```\n${plan}\n```")
}

def applyRoot(String root, String iacCommit) {
    def envName = root.split('/')[2]
    def inputArgs = [message: "Apply Terraform changes to ${root}?", ok: 'Apply']
    if (params.applyApprovers?.trim()) {
        inputArgs.submitter = params.applyApprovers.trim()
    }
    timeout(time: 60, unit: 'MINUTES') {  // no click within an hour: nothing is applied
        input(inputArgs)
    }

    def app
    def recordChanged
    dir(root) {
        // The Terraform values before the apply (a root never applied has none).
        def before = sh(returnStdout: true,
                        script: 'terraform output -json ct_record 2>/dev/null || echo none').trim()
        echo ">> Terraform Apply"
        // The saved plan: exactly what the person saw. A stale plan fails here.
        sh 'terraform apply -input=false -no-color -lock-timeout=5m tfplan'
        app = sh(returnStdout: true, script: 'terraform output -raw app').trim()
        sh 'terraform output -json ct_record > ct-record.json'
        recordChanged = readFile('ct-record.json').trim() != before
    }
    def record = "${env.WORKSPACE}/${root}/ct-record.json"

    echo ">> Identity into the app manifest"
    withCredentials([usernamePassword(credentialsId: 'github-token',
                                      usernameVariable: 'GITHUB_USER', passwordVariable: 'GITHUB_TOKEN')]) {
        athena("set-identity --env ${envName} --app ${app} --record '${record}' " +
               "--config-repo ${configRepoFor(envName)}")
    }
    // Only new values go to Control Tower. A change for every agent (for example a module update)
    // that leaves an agent's values as they were needs no ticket. New values without an open
    // ticket still fail here: an identity must not change outside Control Tower (finding F7).
    if (recordChanged) {
        echo ">> Control Tower: Terraform values"
        athena("report-environment --env ${envName} --app ${app} --record '${record}' --iac-commit ${iacCommit}")
    } else {
        echo ">> Terraform values unchanged: nothing new for Control Tower."
    }
}

// Runs the athena CLI from the pipelines repository with uv.
void athena(String args) {
    sh "uv run --quiet --project '${env.WORKSPACE}/jenkins-ai-platform/athena-pipeline' athena ${args}"
}

// The IaC agent runs as ct-iac: it may create agent accounts, roles and secrets, run the key
// job, and send environment records to Control Tower. It cannot build or deploy.
node('athena-iac-nonprod') {
    def isPr = env.x_github_event == 'pull_request'
    def iacCommit
    def statusContext = isPr ? 'jenkins/terraform-plan' : 'jenkins/terraform-apply'

    withEnv([
        "CT_API_URL=https://cimb-tower-api-66036035638.asia-southeast2.run.app",
        "CT_GATE_MODE=enforce",
        "CT_STATE_DIR=${env.WORKSPACE}/.ct",
        "PIPELINE_RUN_ID=${env.BUILD_URL}"
    ]) {
        try {
            stage('Setup Workspace') {
                iacCommit = setupWorkspace(isPr)
                githubCommitStatus(appGitUrl: params.GIT_CLONE_URL, commit: iacCommit, state: 'pending',
                                   context: statusContext, description: 'terraform')
            }

            stage('Analyze and Deploy Changes') {
                def roots = changedRoots(isPr)
                if (roots.isEmpty()) {
                    echo "No agent Terraform root changed. Nothing to do."
                }
                for (String root in roots) {
                    echo "Processing changes for [${root}]."
                    def changes = planRoot(root)
                    if (isPr) {
                        commentPlan(root)
                    } else if (changes) {
                        applyRoot(root, iacCommit)
                    } else {
                        // Nothing to apply, so no "Apply" click and nothing new for Control Tower.
                        echo "No changes in ${root}: nothing to apply."
                    }
                }
            }
        } catch (e) {
            currentBuild.result = 'FAILURE'
            throw e
        } finally {
            if (iacCommit) {
                githubCommitStatus(appGitUrl: params.GIT_CLONE_URL, commit: iacCommit,
                                   state: currentBuild.result == 'FAILURE' ? 'failure' : 'success',
                                   context: statusContext, description: 'terraform')
            }
        }
    }
}
