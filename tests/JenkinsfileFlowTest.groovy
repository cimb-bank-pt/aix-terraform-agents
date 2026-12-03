// Runs ../Jenkinsfile with fake Jenkins steps and checks which steps run for a PR and a merge.
// Usage: groovy JenkinsfileFlowTest.groovy <repo folder>     (see tests/run.sh)
def root = new File(args[0])

class Aborted extends RuntimeException { Aborted() { super('aborted by user') } }

def run(File root, Map s) {
    def calls = []
    def env = [WORKSPACE: '/ws', BUILD_URL: 'http://j/iac/1/', JOB_NAME: 'terraform-agents'] + (s.env ?: [:])
    def params = [GIT_CLONE_URL: 'https://github.com/o/aix-terraform-agents.git', GIT_BRANCH: 'main',
                  tfStateBucket: 'tf-bucket', pipelinesRepoUrl: 'https://github.com/o/jenkins-ai-platform.git',
                  applyApprovers: s.approvers ?: '', ROOTS: s.rootsParam ?: '']
    def cwd = ['']
    def b = new Binding(env: env, params: params, currentBuild: [result: null])
    ['buildDiscarder', 'logRotator', 'disableConcurrentBuilds', 'parameters', 'string', 'pipelineTriggers',
     'GenericTrigger', 'properties', 'usernamePassword'].each { n -> b.setVariable(n, { Object[] a -> [n, a] }) }
    b.node = { String label, Closure c -> calls << "node ${label}"; c() }
    b.stage = { String n, Closure c -> c() }
    b.withEnv = { List l, Closure c -> l.each { def kv = it.split('=', 2); env[kv[0]] = kv[1] }; c() }
    b.withCredentials = { List l, Closure c -> c() }
    b.timeout = { Map m, Closure c -> c() }
    b.dir = { String d, Closure c -> def old = cwd[0]; cwd[0] = d; try { c() } finally { cwd[0] = old } }
    b.echo = { String m -> }
    b.error = { String m -> throw new RuntimeException(m) }
    b.deleteDir = { -> calls << 'deleteDir' }
    b.checkout = { Map m -> calls << "checkout ${cwd[0] ?: '.'} ${m.branches[0].name} ${m.userRemoteConfigs[0].refspec ?: ''}".trim() }
    b.findFiles = { Map m -> s.roots.collect { [path: "${it}/main.tf".toString()] } }
    b.fileExists = { String p -> s.roots.any { p == "${it}/main.tf".toString() } }
    b.readFile = { String p ->
        if (p == 'ct-record.json') return (s.recordAfter ?: [:])[cwd[0]] ?: "after ${cwd[0]}"
        s.plan ?: "plan of ${p}"
    }
    b.input = { Map m -> calls << "input ${m.message}${m.submitter ? ' by ' + m.submitter : ''}"; if (s.abort) throw new Aborted() }
    b.githubPrComment = { Map m -> calls << "comment #${m.number} ${m.body.readLines()[0]} (${m.body.length()} chars)" }
    b.githubCommitStatus = { Map m -> calls << "status ${m.state} ${m.context} ${m.commit}" }
    b.sh = { arg ->
        String script = arg instanceof Map ? arg.script : arg
        if (arg instanceof Map && arg.returnStatus) {   // terraform plan -detailed-exitcode
            calls << "sh [${cwd[0]}] ${script}"
            def codes = s.planCodes ?: [:]   // not `?: 2`: Groovy reads 0 (no changes) as false
            return codes.containsKey(cwd[0]) ? codes[cwd[0]] : 2   // default: the plan has changes
        }
        if (script == 'git rev-parse HEAD') return 'abc1230000'
        if (script.startsWith('git diff --name-only')) { calls << script; return s.changed.join('\n') }
        if (script == 'terraform output -raw app') return "app-${cwd[0].split('/')[1]}"
        if (script.startsWith('terraform output -json ct_record 2>/dev/null')) return (s.recordBefore ?: [:])[cwd[0]] ?: 'none'
        if (script.contains(' athena ')) { calls << ('athena ' + script.split(' athena ')[1]); return '' }
        calls << "sh [${cwd[0]}] ${script}"
        return ''
    }
    def text = new File(root, 'Jenkinsfile').text.replaceAll(/(?m)^@Library\(.*\) _\s*$/, '')
    def failure = null
    try { new GroovyShell(b).parse(text).run() } catch (e) { failure = e.message }
    return [calls: calls*.toString(), failure: failure]
}

def failures = 0
def check = { String name, boolean ok, Map r ->
    println((ok ? 'ok    ' : 'FAIL  ') + name)
    if (!ok) { failures++; r.calls.each { println "        ${it}" }; println "        failure: ${r.failure}" }
}
def G = 'agents/greeter2/dev', O = 'agents/ofin/prod'
def all = ['agents/greeter2/dev', 'agents/greeter2/prod', 'agents/ofin/dev', 'agents/ofin/prod']
def pr = [x_github_event: 'pull_request', prNumber: '5', prHeadSha: 'feed5', webhookRepoUrl: 'https://github.com/o/aix-terraform-agents.git']
def push = [x_github_event: 'push', webhookRepoUrl: 'https://github.com/o/aix-terraform-agents.git']

// 1. PR: plan + comment, no apply
def r = run(root, [env: pr, roots: all, changed: ["${G}/main.tf", 'README.md']])
check('PR: runs on the IaC agent, checks out the PR head with main to compare',
      r.calls[0] == 'node athena-iac-nonprod' &&
      r.calls.contains('checkout . feed5 +refs/heads/main:refs/remotes/origin/main +refs/pull/5/head:refs/remotes/origin/pr/5') &&
      r.calls.contains('checkout jenkins-ai-platform main') && r.calls.contains('git diff --name-only origin/main...HEAD'), r)
check('PR: init (state prefix of the root), plan to a file, plan as a PR comment', r.calls.findAll { it.startsWith('sh') || it.startsWith('comment') } == [
    "sh [${G}] terraform init -input=false -no-color -backend-config=bucket=tf-bucket -backend-config=prefix=agents/greeter2/dev",
    "sh [${G}] terraform plan -input=false -no-color -lock-timeout=5m -detailed-exitcode -out=tfplan",
    "sh [${G}] terraform show -no-color tfplan > plan.txt",
    "comment #5 ### terraform plan: `${G}` (${'### terraform plan: `'.length() + G.length() + 1 + 5 + "plan of ${G}/plan.txt".length() + 4} chars)"
]*.toString(), r)
check('PR: no Apply click, no apply, no Control Tower call',
      !r.calls.any { it.startsWith('input') || it.contains('apply') || it.startsWith('athena') }, r)
check('PR: GitHub status pending, then success (terraform-plan)',
      r.calls.findAll { it.startsWith('status') } == ['status pending jenkins/terraform-plan abc1230000', 'status success jenkins/terraform-plan abc1230000'], r)

// 2. Merge: plan -> Apply click -> apply -> identity -> Control Tower, root by root
r = run(root, [env: push, roots: all, changed: ["${O}/main.tf", "${G}/variables.tf"], approvers: 'platform-engineers'])
def steps = r.calls.findAll { it.startsWith('input') || it.startsWith('athena') || it.contains('terraform apply') || it.contains('terraform plan') }
check('merge: each root planned, approved, applied, then identity + record (sorted roots)', steps == [
    "sh [${G}] terraform plan -input=false -no-color -lock-timeout=5m -detailed-exitcode -out=tfplan",
    "input Apply Terraform changes to ${G}? by platform-engineers",
    "sh [${G}] terraform apply -input=false -no-color -lock-timeout=5m tfplan",
    "athena set-identity --env dev --app app-greeter2 --record '/ws/${G}/ct-record.json' --config-repo https://github.com/rdxtremeity-1/cloudrun-athena-dev.git",
    "athena report-environment --env dev --app app-greeter2 --record '/ws/${G}/ct-record.json' --iac-commit abc1230000",
    "sh [${O}] terraform plan -input=false -no-color -lock-timeout=5m -detailed-exitcode -out=tfplan",
    "input Apply Terraform changes to ${O}? by platform-engineers",
    "sh [${O}] terraform apply -input=false -no-color -lock-timeout=5m tfplan",
    "athena set-identity --env prod --app app-ofin --record '/ws/${O}/ct-record.json' --config-repo https://github.com/rdxtremeity-1/cloudrun-athena-prod.git",
    "athena report-environment --env prod --app app-ofin --record '/ws/${O}/ct-record.json' --iac-commit abc1230000"
]*.toString(), r)
check('merge: compares the merge commit with its parent', r.calls.contains('git diff --name-only HEAD^ HEAD'), r)
check('merge: no PR comment; status success (terraform-apply)', !r.calls.any { it.startsWith('comment') } &&
      r.calls[-1] == 'status success jenkins/terraform-apply abc1230000', r)

// 3. A module change plans every root
r = run(root, [env: pr, roots: all, changed: ['modules/agent-identity/main.tf']])
check('module change: every root is planned', r.calls.count { it.startsWith('sh') && it.contains('terraform plan -input') } == 4, r)

// 4. A removed root is never destroyed
r = run(root, [env: push, roots: [G], changed: ['agents/oldagent/dev/main.tf']])
check('removed root: nothing runs', !r.calls.any { it.startsWith('sh') || it.startsWith('athena') }, r)

// 5. Nobody clicks Apply (abort or timeout)
r = run(root, [env: push, roots: all, changed: ["${G}/main.tf"], abort: true])
check('no Apply click: no apply, no Control Tower call, status failure',
      !r.calls.any { it.contains('terraform apply') || it.startsWith('athena') } &&
      r.calls[-1] == 'status failure jenkins/terraform-apply abc1230000' && r.failure == 'aborted by user', r)

// 6. A webhook from another repository
r = run(root, [env: [x_github_event: 'push', webhookRepoUrl: 'https://github.com/evil/x.git'], roots: all, changed: []])
check('webhook from another repository: fails before the checkout',
      r.failure?.contains('this job runs only') && !r.calls.any { it.startsWith('checkout') }, r)

// 7. A very long plan is cut to fit a GitHub comment
r = run(root, [env: pr, roots: all, changed: ["${G}/main.tf"], plan: 'x' * 70000])
def size = (r.calls.find { it.startsWith('comment') } =~ /\((\d+) chars\)/)[0][1] as int
check('long plan: the comment stays under the GitHub limit (65536)', size < 65536, r)

// 8. A module change at merge: only roots whose plan has changes ask for "Apply"
r = run(root, [env: push, roots: all, changed: ['modules/agent-identity/main.tf'],
               planCodes: ['agents/greeter2/dev': 2, 'agents/greeter2/prod': 0, 'agents/ofin/dev': 0, 'agents/ofin/prod': 0]])
check('merge, module change: 4 plans, one Apply click (the root with changes), one record',
      r.calls.count { it.contains('terraform plan -input') } == 4 &&
      r.calls.findAll { it.startsWith('input') } == ["input Apply Terraform changes to ${G}?".toString()] &&
      r.calls.count { it.startsWith('athena report-environment') } == 1, r)

// 9. A failed plan (exit code 1) stops the run
r = run(root, [env: push, roots: all, changed: ["${G}/main.tf"], planCodes: [(G): 1]])
check('failed plan: the run stops, no Apply, status failure',
      r.failure?.contains('terraform plan failed') && !r.calls.any { it.startsWith('input') } &&
      r.calls[-1] == 'status failure jenkins/terraform-apply abc1230000', r)

// 10. Values unchanged (a module update for every agent): apply, but no Control Tower report
r = run(root, [env: push, roots: all, changed: ["${O}/main.tf"], recordBefore: [(O): 'same'], recordAfter: [(O): 'same']])
check('unchanged Terraform values: applied, identity checked, no report to Control Tower',
      r.calls.any { it.contains('terraform apply') } && r.calls.any { it.startsWith('athena set-identity') } &&
      !r.calls.any { it.startsWith('athena report-environment') } && r.failure == null, r)

// 11. A manual retry of one root (ROOTS), no webhook: only that root, no git diff
r = run(root, [env: [:], roots: all, changed: [], rootsParam: 'agents/ofin/prod/ agents/nope/dev'])
check('manual ROOTS: only the existing root given, planned and applied',
      !r.calls.any { it.startsWith('git diff') } &&
      r.calls.findAll { it.contains('terraform plan -input') } == ["sh [${O}] terraform plan -input=false -no-color -lock-timeout=5m -detailed-exitcode -out=tfplan".toString()] &&
      r.calls.findAll { it.startsWith('input') } == ["input Apply Terraform changes to ${O}?".toString()], r)

// 12. ROOTS is ignored for a webhook run
r = run(root, [env: push, roots: all, changed: ["${G}/main.tf"], rootsParam: "${O}"])
check('webhook run ignores ROOTS', r.calls.findAll { it.startsWith('input') } == ["input Apply Terraform changes to ${G}?".toString()], r)

System.exit(failures)
