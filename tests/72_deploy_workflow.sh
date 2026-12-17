#!/usr/bin/env bash
# migration-guide, "CI workflow with OIDC", and supply-chain-pinning, "Toolchain upgrades need manual approval":
#   "No static credentials"        no AWS key variable in workflows, examples or docs; role-to-assume is used
#   "Plan uses the read-only role" PR jobs use the plan role variable and `plan -lock=false`
#   "Apply bound to its environment" apply jobs run in <stack>-apply and use only that stack's apply role
#   "Provider bump not automerged" renovate.json: no automerge, approval required for the three managers
# Also runs actionlint on the example (when installed) and the Renovate validator (when npx works).
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { echo "FAIL: $*" >&2; exit 1; }

wf=examples/github-actions/deploy.yml
[ -f "$wf" ] || fail "$wf missing"
[ -f renovate.json ] || fail "renovate.json missing"

# --- No static credentials ---------------------------------------------------------------------
if grep -rnE 'AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY' .github examples/github-actions docs README.md 2>/dev/null; then
  fail "static AWS credentials referenced in workflows or docs"
fi
grep -q 'aws-actions/configure-aws-credentials@' "$wf" || fail "configure-aws-credentials not used"
if grep -v '^[[:space:]]*#' "$wf" | grep -q 'pull_request_target'; then fail "pull_request_target must not be used"; fi
echo "ok: no static credentials"

# --- Stack initialises from env file (variables on AWS) ----------------------------------------
for s in network app; do
  ex="envs/aws/$s.dev.tfvars.example"
  [ -f "$ex" ] || fail "$ex missing"
  grep -Eq '^environment *= *"dev"' "$ex" || fail "$ex does not set environment"
  if grep -Eq '^aws_endpoint' "$ex"; then fail "$ex must not set aws_endpoint"; fi
done
grep -Eq '^state_bucket *= *"' envs/aws/app.dev.tfvars.example || fail "app tfvars example lacks state_bucket"
for f in envs/local/app.*.tfvars; do grep -Eq '^state_bucket *= *"' "$f" || fail "$f lacks state_bucket"; done
if sed -n '/^variable "state_bucket"/,/^}/p' stacks/app/variables.tf | grep -Eq '^ *default *='; then
  fail "stacks/app state_bucket must have no default (bucket names are global)"
fi
echo "ok: envs/aws tfvars examples exist; app state_bucket is required"

# --- Real-AWS target hygiene ---------------------------------------------------------------------
# A TARGET exported in the shell must not reach scripts/tf.sh through make; TARGET=aws on the command
# line must, with a warning. The aws examples agree on the KMS alias bootstrap creates.
out="$(TARGET=aws make -n plan)"
grep -q 'TARGET=local .*tf.sh network dev plan' <<<"$out" || fail "exported TARGET=aws leaked into make plan: $out"
out="$(make -n apply TARGET=aws)"
grep -q 'TARGET=aws .*tf.sh network dev apply' <<<"$out" && grep -q 'WARNING: TARGET=aws' <<<"$out" || fail "make apply TARGET=aws: $out"
benv="$(sed -n 's/^environment *= *"\(.*\)"/\1/p' envs/aws/bootstrap.tfvars.example)"
for f in envs/aws/*.s3.tfbackend.example; do
  grep -q "^kms_key_id *= *\"alias/hcps3-tfstate-$benv\"" "$f" || fail "$f does not name alias/hcps3-tfstate-$benv"
done
python3 -c 'import json,re,sys; p=json.load(open("renovate.json"))["github-actions"]["managerFilePatterns"]; sys.exit(0 if any(re.search(x.strip("/"), "examples/github-actions/deploy.yml") for x in p) else 1)' \
  || fail "renovate github-actions manager does not scan examples/github-actions/"
echo "ok: exported TARGET ignored by make, TARGET=aws warns, aws examples share the bootstrap KMS alias, renovate scans the example workflow"

# --- Apply bound to its environment: the guide states every protection the gate relies on --------
guide=docs/migration-guide.md
for phrase in 'Deployment branches and tags: Selected branches, `main` only' 'Prevent self-review' \
  'it does not include' 'no plan exists yet when they click approve' 'saves the plan as an artifact'; do
  grep -qF "$phrase" "$guide" || fail "$guide lacks: $phrase"
done
grep -q 'limited to `main`' docs/post-incident.md || fail "post-incident auto-apply item lacks the main-only branch restriction"
grep -q 'deployment branches' "$wf" || fail "$wf header lacks the deployment branch restriction"
echo "ok: guide, post-incident checklist and workflow name branch restriction, prevent self-review and the plan gap"

python3 - "$wf" renovate.json <<'PY'
import json, re, sys
import yaml

wf = yaml.safe_load(open(sys.argv[1]))
rn = json.load(open(sys.argv[2]))
def fail(m):
    print("FAIL:", m, file=sys.stderr); sys.exit(1)

jobs = wf["jobs"]
stacks = ["network", "app"]
for s in stacks:
    S = s.upper()
    for kind, other in (("plan", "apply"), ("apply", "plan")):
        j = jobs.get(f"{kind}-{s}") or fail(f"job {kind}-{s} missing")
        steps = j["steps"]
        cred = [x for x in steps if str(x.get("uses", "")).startswith("aws-actions/configure-aws-credentials@")]
        if len(cred) != 1: fail(f"{kind}-{s}: expected one configure-aws-credentials step")
        role = cred[0]["with"].get("role-to-assume", "")
        want = "${{ vars.HCPS3_%s_ROLE_ARN_%s }}" % (kind.upper(), S)
        if role != want: fail(f"{kind}-{s}: role-to-assume is {role!r}, want {want!r}")
        text = json.dumps(j)
        if re.search(r"ROLE_ARN_(?!%s\b)\w+" % S, text): fail(f"{kind}-{s}: references another stack's role")
        if f"{other.upper()}_ROLE_ARN" in text: fail(f"{kind}-{s}: references an {other} role")
        perms = j.get("permissions", {})
        if perms.get("id-token") != "write": fail(f"{kind}-{s}: id-token: write missing")
    # plan job
    p = jobs[f"plan-{s}"]
    if "pull_request" not in p["if"]: fail(f"plan-{s}: not limited to pull_request")
    if "environment" in p: fail(f"plan-{s}: must not use an environment")
    runs = " ".join(x.get("run", "") for x in p["steps"])
    if not re.search(rf"tf\.sh {s} .* plan .*-lock=false", runs): fail(f"plan-{s}: no plan -lock=false")
    if re.search(r"\bapply\b", runs): fail(f"plan-{s}: runs apply")
    # apply job
    a = jobs[f"apply-{s}"]
    if a.get("environment") != f"{s}-apply": fail(f"apply-{s}: environment is {a.get('environment')!r}")
    if "refs/heads/main" not in a["if"]: fail(f"apply-{s}: not limited to main")
    if a["concurrency"].get("cancel-in-progress") is not False: fail(f"apply-{s}: cancel-in-progress must be false")
    runs = " ".join(x.get("run", "") for x in a["steps"])
    if "-lock=false" in runs: fail(f"apply-{s}: must take the lock")
    if not re.search(rf"apply .*tfplan", runs): fail(f"apply-{s}: does not apply a saved plan")
for name, j in jobs.items():
    s = name.split("-", 1)[1]
    runs = "\n".join(x.get("run", "") for x in j["steps"])
    if f'envs/aws/{s}.$HCPS3_ENV.tfvars' not in runs: fail(f"{name}: does not provide envs/aws/{s}.<env>.tfvars")
    if s == "app" and "state_bucket" not in runs: fail(f"{name}: app variables lack state_bucket")
if jobs["apply-app"].get("needs") != "apply-network" and jobs["apply-app"].get("needs") != ["apply-network"]:
    fail("apply-app must need apply-network")
print("ok: plan jobs use plan roles with -lock=false; apply jobs bound to <stack>-apply and their own role")

# Renovate
if rn.get("automerge") is not False: fail("renovate: top-level automerge must be false")
if rn.get("dependencyDashboardApproval") is not True: fail("renovate: top-level approval required")
if rn.get("lockFileMaintenance", {}).get("enabled") is not False: fail("renovate: lockFileMaintenance must be off")
def walk(o):
    if isinstance(o, dict):
        if o.get("automerge") not in (None, False): fail("renovate: automerge enabled somewhere")
        for v in o.values(): walk(v)
    elif isinstance(o, list):
        for v in o: walk(v)
walk(rn)
rules = rn["packageRules"]
def rule(label):
    r = [x for x in rules if label in x.get("addLabels", [])]
    if len(r) != 1: fail(f"renovate: expected one rule labelled {label}")
    return r[0]
for label in ("terraform", "terraform-provider", "github-actions"):
    r = rule(label)
    if r.get("automerge") is not False or r.get("dependencyDashboardApproval") is not True:
        fail(f"renovate: rule {label} needs automerge false and approval true")
if rule("github-actions").get("pinDigests") is not True: fail("renovate: github-actions must pinDigests")
if "supply-chain" not in rn.get("labels", []): fail("renovate: supply-chain label missing")
if not any(m.get("customType") == "regex" and ".terraform-version" in json.dumps(m) for m in rn.get("customManagers", [])):
    fail("renovate: .terraform-version regex manager missing")
print("ok: renovate.json has no automerge and requires approval for terraform, provider and action updates")
PY

if command -v actionlint >/dev/null 2>&1; then
  actionlint "$wf" || fail "actionlint reported problems"
  echo "ok: actionlint"
else
  echo "SKIP: actionlint not installed"
fi
bash scripts/check-action-pins.sh examples/github-actions >/dev/null || fail "example workflow has unpinned references"
echo "ok: actions pinned"

if command -v npx >/dev/null 2>&1; then
  out="$(npx --yes --package renovate@42.99.0 renovate-config-validator --strict 2>&1)" || { echo "$out" >&2; fail "renovate-config-validator failed"; }
  echo "$out" | grep -q 'validated successfully' || { echo "$out" >&2; fail "renovate validator gave no success line"; }
  echo "ok: renovate-config-validator"
else
  python3 -c 'import json; json.load(open("renovate.json"))'
  echo "SKIP: npx not installed; renovate.json only JSON-parsed"
fi
echo "PASS: 72_deploy_workflow"
