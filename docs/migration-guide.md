# Migration guide

This guide moves Terraform state from HCP Terraform workspaces to an S3 bucket that you own, and
replaces what a workspace did (variables, runs, locking, access control) with plain Terraform, S3 and
GitHub Actions. Everything runs locally against the Floci emulator, so each command can be tried
before it touches a real account. For the incident that prompted this, see the
[README](../README.md); for the credential and log clean-up, see [post-incident.md](post-incident.md).

## Contents

- [Choose a path](#choose-a-path)
- [HCP Terraform concepts and their replacements](#hcp-terraform-concepts-and-their-replacements)
- [Provider mirror](#provider-mirror)
- [Path A: copy state out of HCP](#path-a--copy-state-out-of-hcp)
- [Path B: rebuild state by import](#path-b--rebuild-state-by-import)
- [Rollback](#rollback)
- [Audit the migration](#audit-the-migration)
- [CI with GitHub OIDC](#ci-with-github-oidc)
- [Return to HCP Terraform](#return-to-hcp-terraform)

## Choose a path

Decide per workspace, not per organisation.

| Situation | Path |
|-----------|------|
| The workspace is reachable and its current state can be downloaded | [Path A](#path-a--copy-state-out-of-hcp): copy the state, keep its history |
| The workspace is unreachable, or its state is lost or untrusted, but the resources still exist | [Path B](#path-b--rebuild-state-by-import): import the resources into a new state |
| Some workspaces are reachable and others are not | Path A for the first group, Path B for the second. Do dependencies first: a stack that reads another stack's outputs needs that stack's state in S3 before it can plan |

If the S3 state existed and a good version is still in the bucket, [Rollback](#rollback) is simpler
than either path. Both paths end with a plan that reports no changes; do not apply anything until it does.

## HCP Terraform concepts and their replacements

| HCP Terraform | Replacement here |
|---------------|------------------|
| Workspace | A root module plus a state key `<stack>/<env>/terraform.tfstate` in the shared bucket. `scripts/tf.sh <stack> <env> ...` sets the key |
| Terraform variables | `envs/<target>/<stack>.<env>.tfvars`, passed as `-var-file` by `scripts/tf.sh` |
| Sensitive variables | SSM Parameter Store `SecureString` or Secrets Manager, read through a data source. Never a tfvars file in git |
| Variable sets | A tfvars file shared by several stacks, or a shared SSM path (`/<org>/shared/...`) that each stack reads |
| Run triggers | `needs:` between jobs in the workflow (`apply-app` needs `apply-network`) |
| Remote runs and the plan UI | A plan job on every pull request; apply jobs in GitHub environments limited to `main`, with required reviewers who approve the job, not a saved plan |
| State versions | S3 object versions of the state key; restore with `make state-rollback` |
| `tfe_outputs` and remote state sharing | `terraform_remote_state` with the `s3` backend, as `stacks/app` does for `stacks/network` |
| Team and workspace access | IAM plan and apply roles per stack, assumed through GitHub OIDC |
| Workspace locking | The native S3 lock (`use_lockfile = true`, an `.tflock` object next to the state) |
| Auto-apply | An explicit apply job on the default branch, gated by its environment (branch restriction plus reviewers) |

### Sensitive values

An HCP sensitive variable was a value that Terraform received and kept in state. Keep the value out
of Terraform's inputs instead: store it in SSM Parameter Store or Secrets Manager (created and
rotated outside Terraform) and read it where it is used.

```hcl
data "aws_ssm_parameter" "db_password" {
  name            = "/${local.prefix}/app/db_password"
  with_decryption = true
}
# use data.aws_ssm_parameter.db_password.value; mark outputs that carry it sensitive = true
```

A data source still writes the value into the state file, so the bucket's KMS key and policy
matter. Where a resource only needs a reference, pass the parameter name or ARN and let the
workload read the value at run time. `stacks/app` does this for `api_token`: it creates a
`SecureString` with a placeholder, ignores later value changes, and the real value is set
out of band.

## Provider mirror

### Why

During a registry or HCP Terraform outage, `terraform init` cannot download providers. A local
filesystem mirror removes that dependency: providers are fetched once, kept on disk, and installed
from there. HCSEC-2026-64 advised pinning dependencies and using official channels; the mirror
builds on that by keeping the exact pinned provider versions available locally. It does not
replace the lock file, which still verifies every package by hash.

### Build it

```sh
make mirror
```

This runs `terraform providers mirror` for the host platform and `linux_amd64` in every root
module (found by `scripts/check-lockfiles.sh --list`) into `./.mirror`, then writes
`.mirror/terraformrc`. The config has a `filesystem_mirror` block for `registry.terraform.io/*/*`
and no `direct` block, so init cannot fall back to the registry. Building needs registry access
once. `.mirror/` is gitignored.

### Use it

```sh
export TF_CLI_CONFIG_FILE="$PWD/.mirror/terraformrc"
terraform -chdir=stacks/network init -lockfile=readonly
```

`-lockfile=readonly` makes init fail instead of rewriting `.terraform.lock.hcl`, so the committed
hashes are what gets checked against the mirrored packages.

### Verify it offline

`tests/25_provider_mirror.sh` locks a throwaway module for the five platforms, builds a mirror for
it, and runs init with `TF_CLI_CONFIG_FILE` set to the mirror config, `TF_PLUGIN_CACHE_DIR` unset,
and `HTTPS_PROXY`/`HTTP_PROXY` pointing at a closed local port with an empty `NO_PROXY`; it then
checks that the lock file is byte-identical. A negative control runs the same init with a `direct {}`
config and must fail, which proves the block is real. This proxy block replaces the hosts-file
override inside a container that design.md suggested, because it needs no container and blocks the same requests.

### Keep it current

The mirror holds only the versions that were locked when it was built. Rebuild it with
`make mirror` after every `make lock` that changes a provider version or hash; otherwise init
fails with a lock mismatch or a missing package.

## Path A — copy state out of HCP

Use Path A while the HCP Terraform workspace is still readable. It moves the workspace's state into
the stack's S3 key unchanged, so Terraform keeps managing the same resources with the same history.

### Flow

```sh
make path-a STACK=network ENV=dev STATE_FILE=network-dev.tfstate
```

`scripts/path-a.sh <stack> <env> <state-file>` does the following and stops at the first problem:

1. Checks the file's lineage against `EXPECTED_LINEAGE` (or `.hcp-sim/<stack>-<env>.lineage`). With
   neither, it prints the lineage and asks for it to be typed back, and it refuses when stdin is not a
   terminal. Nothing has touched S3 at this point.
2. `scripts/tf.sh <stack> <env> init -reconfigure` switches the stack to the S3 backend.
3. If the S3 key already holds a state with the same lineage and an equal or higher serial, the run
   reports "already migrated" and goes straight to the checks. Any other existing state stops it.
4. Writes the file to the empty key, then runs `terraform state push <file>`, never with `-force`.
5. Checks that the S3 state carries the file's lineage and serial.
6. `plan -refresh-only -detailed-exitcode`: exit 2 means something changed outside Terraform after
   the snapshot, and the script stops. Review the drift. To accept it, run
   `scripts/tf.sh <stack> <env> apply -refresh-only`, then run Path A again.
7. `plan -detailed-exitcode` must exit 0.

Locally, `make simulate-hcp STACK=network ENV=hcpsim` stands in for the workspace. It applies the
stack with a local state under `.hcp-sim/` and records that state's lineage. `make path-a` then reads
`.hcp-sim/<stack>-<env>.tfstate` by default. `tests/50_path_a.sh` runs a clean migration, a lineage
mismatch and an out-of-band VPC tag change on the `hcpsim` environment.

In the real migration the state file comes from HCP: either `terraform state pull > <file>` in a
working directory still configured for the workspace, or the current state version downloaded
through the API (`scripts/path-a-hcp.sh`). Take the expected lineage from the workspace itself, for
example from an earlier state version or the workspace's state page, not from the downloaded file.

### Real HCP Terraform

`scripts/path-a-hcp.sh <stack> <env>` downloads the workspace's current state through the HCP
Terraform (TFE) API and hands it to `scripts/path-a.sh`:

```sh
export TF_TOKEN_app_terraform_io=...        # a token that can read the workspace's state
export HCP_ORG=my-org HCP_WORKSPACE=network-dev
export EXPECTED_LINEAGE=<uuid noted from the HCP UI or an earlier `terraform state pull`>
scripts/path-a-hcp.sh network dev
```

- It is opt-in. Without the token, `HCP_ORG` and `HCP_WORKSPACE` it exits non-zero, names each
  missing variable and makes no API call. `HCP_HOSTNAME` selects another host (default
  `app.terraform.io`); the token variable is then `TF_TOKEN_<hostname with dots as underscores>`.
- It is read-only against HCP: `GET` the workspace, `GET` its `current-state-version`, `GET` the
  state download. It checks that the downloaded file's serial equals the API's serial.
- The state goes to a `mktemp` file with mode 600 that is deleted when the script exits, because
  state can hold secrets. The token never appears on a command line or in output.
- The downloaded lineage is not trusted. `EXPECTED_LINEAGE` (or the interactive confirmation) must come
  from somewhere independent; otherwise the check compares the file with itself.
- It does not lock the workspace, since that is a write. After success it prints the UI step and the
  `curl` command for `POST /workspaces/:id/actions/lock`; run it yourself once you are satisfied.
- `HCP_API_BASE` exists for tests only (it permits plain `http://127.0.0.1:<port>`). CI exercises the
  script against a local mock of the three endpoints (`tests/52_path_a_hcp.sh`), never against the
  live HCP API, so the first run against a real workspace is untested by CI: try it on a
  non-critical workspace first.

### Lineage and serial

Every state has a **lineage**, a UUID set when the state is first created, and a **serial**, which
goes up with each write. Two states with the same lineage are snapshots of the same history; a
different lineage is a different state, such as the wrong workspace or a state recreated from
scratch. Terraform refuses to replace a remote state with one of another lineage or a lower serial.

### Why never `-force`

`state push -force` turns off exactly those two checks. A wrong file, an old snapshot or a race with
another writer would silently replace the record of real infrastructure. If push refuses, find out
why. Do not force it. The S3 bucket keeps object versions, so a bad write can be rolled back, but
skipping the check would allow the bad write in the first place.

### Why the first write is not a plain `state push`

With Terraform 1.15.9, `state push` and `init -migrate-state` into an **empty** S3 key both throw
the pushed lineage away. Before the first write, the remote state manager re-reads the key, finds
nothing and generates a new lineage with serial 1. Path A therefore uploads the file unchanged with a
create-only PUT (`If-None-Match: *`, with the backend's KMS key), which fails if any object exists.
It then runs `state push` without `-force` as Terraform's own check: push refuses a lineage or
serial conflict, and it writes nothing when the states are identical.

## Path B — rebuild state by import

Use Path B when there is no state to copy: the HCP workspace is gone or unreadable, or the S3 state
was lost and no usable object version is left for [Rollback](#rollback). The resources still exist;
Path B finds them and imports them into a new, empty state with `import {}` blocks. If a good state
version still exists, roll back or use Path A instead: they keep the state's history, Path B does not.

### Flow

```sh
make path-b STACK=app ENV=dev
```

`scripts/path-b.sh <stack> <env>` does the following and stops at the first problem:

1. **Discover.** `recovery/discover` is a root module with data sources only (no backend; its local
   state holds just the outputs and is deleted afterwards). It finds the stack's resources by the
   `migration-demo:stack` and `migration-demo:env` tags every stack sets through `default_tags`, and
   outputs their import IDs. The IDs come from Terraform, not from the AWS CLI. Two resources cannot
   be found by tag: the IAM role (IAM is not in the tagging API; it is read by name and its tags are
   checked) and its inline policy (no data source; the import ID is `<role>:<policy name>`). Every
   lookup must find exactly one match: two VPCs with the same tags, for example, stop the run instead
   of importing the wrong one.
2. **Stage.** The IDs go to `stacks/<stack>/recovery.auto.tfvars.json` (variable `recovery_ids`) and
   `recovery/<stack>/imports.tf` is copied to `stacks/<stack>/imports_recovery.tf`. Both are
   gitignored or temporary and are removed when the script exits, also on failure.
3. **Plan.** `scripts/tf.sh <stack> <env> init -reconfigure`, then a saved plan, printed in full. A
   wrong or stale ID fails here (`Cannot import non-existent remote object`) and nothing is imported.
4. **Import-only guard.** `terraform show -json` of the saved plan must contain nothing but no-ops
   for managed resources (imports, or resources already in state) and reads of data sources. Any
   create, update, replace or destroy stops the run before anything is applied, for example when a
   resource was changed by hand and the import would be followed by an update, or when a resource is
   missing and would be created. Fix the configuration or the infrastructure, then run Path B again.
5. **Apply** the saved plan: imports only. With nothing to import, the apply is skipped.
6. **Check.** Without the import blocks, `plan -detailed-exitcode` must exit 0.

Recover `network` before `app`: the app stack reads the network state's outputs.

### The `for_each` import

One `import` block can import several instances of a `for_each` resource. The network stack keys its
subnets by AZ suffix, so discover outputs `subnet_ids = { a = "subnet-…", b = "subnet-…" }` and

```hcl
import {
  for_each = var.recovery_ids.subnet_ids
  to       = aws_subnet.private[each.key]
  id       = each.value
}
```

imports `aws_subnet.private["a"]` and `["b"]`. The app stack does the same for its SSM parameters
(`aws_ssm_parameter.config["log_level"]`, …). The keys must match the stack's own `for_each` keys;
a key the configuration does not have is an error at plan time.

### Idempotency

Running Path B again on a state that already holds the resources is safe. An `import` block whose
target address is already in state is a no-op (Terraform 1.5 and later), so the second run plans
`No changes`, imports nothing, skips the apply and leaves the S3 object untouched.

### Lineage

A state rebuilt by import is a new history. Writing to an empty S3 key, Terraform 1.15.9 creates a
new lineage with serial 1 (see "Why the first write is not a plain `state push`" above). Path A has
to work around that; for Path B it is correct, since nothing links the new state to the lost one.
It also means [Rollback](#rollback) refuses to restore a version from before the loss without
`ALLOW_LINEAGE_CHANGE=1`.

### Resources without configuration

Path B needs configuration for every resource it imports: the stack's `.tf` files. For a resource
that exists but has no configuration at all, `terraform plan -generate-config-out=generated.tf` with
an `import` block writes a first draft of it; `examples/generate-config` walks through that.

### Tested locally

`tests/60_path_b.sh` runs on its own environment, `pbtest` (`envs/local/pbtest.s3.tfbackend`, VPC
`10.45.0.0/16`), so `network/dev` and `app/dev` are never deleted; the procedure is the same for every
environment. It applies network and app, deletes every version of the `app/pbtest` state as
break-glass, checks that the guard stops on an out-of-band SSM change, recovers the state with
`make path-b STACK=app ENV=pbtest` (11 imports, `plan -detailed-exitcode` 0), runs it a second time
(nothing imported, state object unchanged), and recovers `network/pbtest` the same way.

### Generated configuration

When the resource blocks are missing as well, `terraform plan -generate-config-out=generated.tf` can
write them from an `import` block. [`examples/generate-config`](../examples/generate-config) runs it on
an unmanaged SSM parameter (`make generate-config`): the generated block is not usable as written (it
sets computed attributes such as `arn` and `version`, and `value = null`), so the script edits it the
way a reviewer would, imports, and checks that the next plan reports no changes. Always review generated
configuration before keeping it; `make generate-config-clean` removes the example.

## Rollback

Every write to a state key creates a new S3 object version, so a bad push (a wrong file pushed with
`state push`, a bad Path A or Path B run, a faulty apply) can be undone by restoring an earlier version.

```sh
make state-rollback STACK=network ENV=dev LIST=1                # list versions: id, time, size, serial, lineage
make state-rollback STACK=network ENV=dev                       # restore the version just before the current one
make state-rollback STACK=network ENV=dev VERSION_ID=<id>       # restore a specific version
```

`scripts/state-rollback.sh <stack> <env> [--list]` downloads each version (to a private temporary file,
removed afterwards) to show its serial and lineage. To restore, it copies the chosen version over the
current key with `s3api copy-object` and the backend's KMS key, checks the result byte for byte, then runs
`terraform plan -detailed-exitcode`, which must exit 0, and prints the restored serial.

**Why copy and not delete.** Deleting the bad version would also work, but state deletes are break-glass
only in the bucket policy, and deleting destroys the evidence of what went wrong. A copy leaves the bad
version in the history and needs no delete permission.

**Who can roll back.** The stack's own apply role: it has `s3:ListBucketVersions` limited to
`s3:prefix` `<stack>/*`, `s3:GetObjectVersion` and `PutObject` on `<stack>/*`, and `kms:Decrypt`/`Encrypt`
on the state key, which is what listing, downloading and copying a version needs. It cannot roll back
another stack. The final `terraform plan` also needs the stack's infrastructure read permissions
(see [CI with GitHub OIDC](#ci-with-github-oidc)). Break-glass is only needed to delete versions. The restored state is a new version with a higher VersionId but the same bytes, and therefore the
same serial, as the old one. Rolling back twice in a row toggles between two versions, so use `LIST=1` and
`VERSION_ID` when more than one write has to be undone.

**Lineage.** The script refuses a version whose lineage differs from the current state's, because a
different lineage is a different state history (see "Why the first write is not a plain `state push`"
above for one way that happens). Set `ALLOW_LINEAGE_CHANGE=1` only when that is intended.

**The lock.** The script refuses while `<key>.tflock` exists, because a Terraform run holds the lock. It
does not take the lock itself: the check and the copy are not atomic. Before a rollback, confirm that no
plan or apply is running or starting for that stack and environment (pause CI for it). A stale lock is
removed with `terraform force-unlock`, not by this script.

After a rollback, the infrastructure may differ from the restored state if something was applied between
the two versions. The final plan shows that; resolve it with a normal plan and apply, never with `-force`.

## Audit the migration

After moving many roots, check that nothing was skipped and nothing is left behind:

```sh
scripts/audit-state-keys.sh --bucket my-tfstate [--prefix team-a/] [--declared keys.txt] repo-a repo-b
make audit      # this repository, against Floci
```

The script collects the keys declared in code, compares them with the `*.tfstate` objects in the
bucket (`aws s3api list-objects-v2`, honouring `AWS_ENDPOINT_URL`) and prints two sorted lists:

- **declared, no state**: a root whose key has no object. It was never applied, or its state was lost.
- **state, no root**: an object no root declares. It is left over from a removed root, a renamed key
  or a root nobody passed to the audit.

It exits 1 when either list has entries and 0 when both are empty. Declared keys are the literal
`key = "..."` lines inside `backend "s3"` blocks of the `*.tf` files under the given directories
(`.terraform/` is skipped). Keys computed outside the code, such as this repository's
`<stack>/<env>/terraform.tfstate` from `scripts/tf.sh`, go in a `--declared` file, one per line.
`.tflock` objects are ignored; workspace states (`env:/<workspace>/<key>`) are ordinary keys, so list
them in the `--declared` file. `make audit` also reports leftovers of the test environments (`pbtest`
and others) when their tests have not cleaned up.

## CI with GitHub OIDC

The example workflow `examples/github-actions/deploy.yml` plans every stack on pull requests and
applies it on `main`. It lives under `examples/` so it does not run in this reference repository;
copy it to `.github/workflows/deploy.yml` in yours. AWS access uses
`aws-actions/configure-aws-credentials` with a role ARN and a short-lived OIDC token. No
long-lived AWS access key is stored in secrets or anywhere else.

### Setup

1. Create the account's GitHub OIDC provider (`token.actions.githubusercontent.com`) once, outside
   this repository, and note its ARN.
2. Apply `bootstrap` with `github_repository = "owner/repo"` and `github_oidc_provider_arn = "<arn>"`
   in `envs/aws/bootstrap.tfvars`, through `bash scripts/bootstrap.sh aws`. It uses its own data
   directory (`bootstrap/.terraform-aws`), so a quickstart against Floci never leaves a backend
   behind that the AWS run could copy from; it only ever migrates the local state it has just written,
   and it shows the plan and asks before applying (`AUTO_APPROVE=1` skips the question).
   It creates `hcps3-plan-<stack>` (read-only, trusted for `repo:owner/repo:pull_request`) and
   `hcps3-apply-<stack>` (trusted only for `repo:owner/repo:environment:<stack>-apply`).
3. Give the roles infrastructure permissions. The state policies only cover the state bucket and its KMS key;
   a plan also has to read the stack's resources and an apply has to change them.
   - Plan roles get an inline `infra-read` policy scoped to what their stack refreshes, for the
     environments in `stack_environments` (default `["dev"]`): `ec2:Describe*` for network;
     for app, bucket reads on `hcps3-<env>-app-*`, `ssm:GetParameter*` on `/hcps3-<env>/app/*`,
     `kms:Decrypt` only via SSM and only for those parameter ARNs (`kms:EncryptionContext:PARAMETER_ARN`,
     needed to refresh the `SecureString`), and role reads on `hcps3-<env>-app-*`. No managed policy
     is attached by default. `plan_policy_arns` adds managed policies per stack; AWS `ReadOnlyAccess`
     there is convenient for a new stack but lets every pull request read all buckets and parameters
     it covers. The bucket policy still limits each stack's plan and apply roles to an allowlist
     (their own prefix plus the states they consume) whatever is attached, so other stacks, the
     bootstrap state, a stack added later and keys at the bucket root stay unreadable. The
     allowlist is per stack, not per environment: a `dev` role of a stack can read that stack's
     (and its consumed stacks') `prod` state if both live in one bucket; use one bucket per
     environment when that matters. Each stack adds one statement (about 0.5 KB) to the bucket
     policy, so around 30 stacks approach the 20 KB policy limit.
   - Apply roles get nothing by default. Create one policy per stack and pass it in
     `apply_policy_arns = { network = ["<arn>"], app = ["<arn>"] }`. `examples/iam/network-apply.json`
     and `examples/iam/app-apply.json` are starting points for the demo stacks: replace `REGION`,
     `ENV` and `ACCOUNT_ID`. The network policy creates VPC, subnets and security groups only with the
     stack's `migration-demo:stack`/`env` tags, tags only at creation, and changes only resources
     carrying those tags. The app policy covers the artifact bucket and the SSM parameters and only
     *reads* the task role: it grants no IAM writes, so the first apply that has to create or change
     the role stops with `AccessDenied` on `iam:CreateRole`/`iam:PutRolePolicy`. That is deliberate;
     see "IAM writes in an apply role" below before adding them. These examples were written from the
     stacks' resource list and not run on a real account: run the first apply, then add or tighten
     actions from CloudTrail's `AccessDenied` events.

   **IAM writes in an apply role.** A role that may create roles and write their policies can make
   itself an administrator (create a role that trusts it, attach `AdministratorAccess`, assume it).
   If a stack manages IAM, either keep that part out of CI (an admin applies it) or bind it with a
   permissions boundary, and check these before the first apply:
   - Allow `iam:CreateRole`, `iam:PutRolePolicy` and `iam:AttachRolePolicy` only with the condition
     `iam:PermissionsBoundary` equal to your boundary ARN, deny `iam:PutRolePermissionsBoundary`,
     `iam:DeleteRolePermissionsBoundary` and edits of the boundary policy, and grant no
     `iam:PassRole` or `iam:UpdateAssumeRolePolicy` beyond what the stack needs.
   - Roles HCP created without a boundary cannot be managed under that condition: an admin sets the
     boundary on them once (`aws iam put-role-permissions-boundary`) before CI takes over.
   - Every way the stack gets its variables must pass the boundary (`permissions_boundary_arn` in
     the app stack): committed tfvars *and* anything CI writes, or `CreateRole` is denied.
   The demo does not ship such a policy because it was never run against a real account.

4. Create the GitHub environments `network-apply` and `app-apply` (Settings > Environments) with all
   three protections; without any one of them the gate is weaker than it looks:
   - **Deployment branches and tags: Selected branches, `main` only.** For a job that names an
     environment, the OIDC `sub` claim is `repo:owner/repo:environment:<name>`; it does not include
     the ref. The apply role's trust therefore cannot tell a job on `main` from a job in a pull
     request whose author edited the workflow to name `app-apply`. The branch restriction is what
     stops that job from entering the environment and getting a token for the role.
   - **Required reviewers**, with **Prevent self-review** on, so the person who triggered the
     run cannot approve its apply.
   - Optionally a wait timer, and admins not allowed to bypass the protections.

   What the reviewers approve is the *job*, before it runs: the apply job plans and applies in one
   go, so no plan exists yet when they click approve. Review the plan of the pull request (its plan
   job prints it) before merging, and check that nothing else was merged to `main` in between. For
   a stricter flow, split it in two: a job on `main` saves the plan as an artifact, and the gated
   job applies exactly that file after the reviewers have read it. The example does not do this,
   because the planning job would need state access with the lock outside the environment, which
   needs its own role and trust; build it if your change process requires approve-what-you-saw.
5. Add repository **variables** (not secrets; ARNs identify a role, they do not authenticate):
   `HCPS3_PLAN_ROLE_ARN_NETWORK`, `HCPS3_PLAN_ROLE_ARN_APP` from the `plan_role_arns` output,
   `HCPS3_APPLY_ROLE_ARN_NETWORK`, `HCPS3_APPLY_ROLE_ARN_APP` from `apply_role_arns`,
   plus `HCPS3_STATE_BUCKET` and `HCPS3_STATE_KMS_ALIAS`. The workflow writes
   `envs/aws/<env>.s3.tfbackend` from the last two (the `.example` file shows the shape).
   Stack variables come from `envs/aws/<stack>.<env>.tfvars`: copy `network.dev.tfvars.example` and
   `app.dev.tfvars.example`, adjust and commit them (they hold no secrets). Without a committed file
   each job writes `environment`, `region` and, for app, `state_bucket` (from `HCPS3_STATE_BUCKET`).
   `state_bucket` has no default on purpose: bucket names are global, and a default name could
   resolve to a bucket in somebody else's account.
6. Copy the workflow and set `HCPS3_ENV` if you do not use `dev`.

`apply-app` needs `apply-network`, because the app stack reads the network stack's state. Applies
use `concurrency` per stack with `cancel-in-progress: false`, so a running apply is never cancelled.
Fork pull requests get no OIDC token and therefore cannot plan; do not use `pull_request_target`
to change that.

### Why plans do not lock

Pull request plans run `terraform plan -lock=false`. The plan role is read-only, so it cannot write
the `.tflock` object, and a plan changes no state. Skipping the lock also means a plan on a pull
request never blocks a real apply. Apply jobs take the lock as usual.

### Dependency updates

`renovate.json` opens Terraform CLI, provider and GitHub Action updates only after approval on the
dependency dashboard, never automerges them, and keeps actions pinned to a commit digest. A
provider bump arrives as a pull request whose `.terraform.lock.hcl` diff is the thing to review.
This is the CI side of HCSEC-2026-64's advice to temporarily avoid automated upgrades: updates are
proposed, but a person decides when each one lands. Validate the file with
`npx --yes --package renovate@42.99.0 renovate-config-validator --strict`.

## Return to HCP Terraform

Move a stack back only when HCP Terraform is restored, your team trusts it again and the team
has decided to return. The S3 setup keeps working in the meantime; there is no deadline.

1. **Freeze applies.** Pause the apply jobs for the stack (disable the workflow or the environment).
   A write to either backend during the move would be lost.
2. **Export the state from S3.** Run `scripts/tf.sh <stack> <env> init -reconfigure`, then
   `scripts/tf.sh <stack> <env> state pull > <stack>-<env>.tfstate`. Keep the file private: it can hold
   secrets. Note its `lineage` and `serial`.
3. **Replace the backend.** Remove the `backend "s3" {}` block and add a `cloud {}` block naming the
   organisation and workspace. Create the workspace empty first, with the execution mode you want
   (local execution is fine until the first check passes).

   ```hcl
   terraform {
     cloud {
       organization = "my-org"
       workspaces {
         name = "network-dev"
       }
     }
   }
   ```

4. **Move the state.** Run `terraform init`. Terraform detects the change of backend and offers to copy
   the existing state into the `cloud` workspace; answer yes. If you prefer to do it by hand, run
   `terraform init` with the workspace still empty and then `terraform state push <file>` without
   `-force`.
5. **Verify.** In the HCP UI, check that the workspace's current state version has the lineage and
   serial you noted in step 2, and that `terraform state pull` returns the same resources.
6. **Plan before anything else.** Run a plan in HCP. It must report no changes. If it does not, find out why
   (missing variables, a different provider version, drift) before any apply.
7. **Re-enable auto-apply deliberately.** HashiCorp turned it off on every workspace; switch it on per
   workspace only after the plan is clean and the team has decided.
8. **Keep the fallback.** Leave the S3 bucket, its object versions and the stack's plan and apply
   roles in place. The last state written there is your way back if HCP is unavailable again.

The reverse trip is symmetrical: Path A with the state pulled from HCP, as described above.
