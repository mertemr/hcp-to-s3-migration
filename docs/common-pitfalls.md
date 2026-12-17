# Common pitfalls when moving off HCP Terraform

A checklist of choices that tend to hold up and of mistakes that come up when many root
modules move from HCP Terraform to an S3 backend at once, for example after
[HCSEC-2026-64](https://discuss.hashicorp.com/t/hcsec-2026-64-security-update-regarding-hashicorp-ci-systems-updated-december-15-2026/78844).
Each pitfall says why it happens, how to detect it and how to fix it.

## Choices that hold up

- **One state bucket, one key scheme.** For example `<repo>/<scope>/<component>/terraform.tfstate`.
  One bucket means one policy, one KMS key, one place to audit and one place to look when
  something is missing. The key is the only thing a root module has to get right.
- **Bootstrap the bucket's own root on local state.** Apply the root that creates the bucket and key
  with local state, then migrate it into the bucket it has just created. After that nothing special
  remains about it. See `scripts/bootstrap.sh`.
- **Native S3 locking, no DynamoDB.** `use_lockfile = true` needs no extra table, no extra role
  permissions and nothing to forget to create. A lock is an `.tflock` object next to the state.
- **Modules off the HCP private registry.** The private registry is part of HCP, so an HCP outage is
  also a module-registry outage. Reference modules as `git::https://...?ref=<tag>` and treat tags as
  immutable.
- **CI runs `init -reconfigure`.** A cached `.terraform` directory can still carry the old `cloud`
  backend, and a plain `init` then tries to migrate state out of it. `-reconfigure` ignores the
  previous backend configuration and uses what the code says.
- **OIDC trust per environment, in both subject formats.** Give each environment its own role, and let
  its trust policy accept GitHub's classic subject (`repo:org/repo:environment:<name>`) and the
  immutable one (`repo:org@<id>/repo@<id>:environment:<name>`), so a repository switched from one
  format to the other keeps working.
- **Path A where possible, rebuild elsewhere.** Copy workspaces whose state can still be downloaded
  unchanged ([Path A](migration-guide.md#path-a--copy-state-out-of-hcp)), and rebuild the others with
  `imports.tf` files ([Path B](migration-guide.md#path-b--rebuild-state-by-import)).
- **Consumers read S3, not HCP outputs.** Switch roots that use HCP workspace outputs to
  `terraform_remote_state` with the `s3` backend, in the same pull request as the producer's move,
  so the dependency order stays explicit.

## Pitfalls

### 1. Roots moved to S3 in code but never applied

- **Why.** The backend block is changed and merged, but nobody runs an apply, so the S3 key is never
  written. The resources keep running unmanaged, and CI plans do not complain because a plan against
  an empty state only shows creates that nobody reads.
- **Detect.** `make audit` (or `scripts/audit-state-keys.sh`) lists the root under "declared, no state".
- **Fix.** For each root, choose [Path A](migration-guide.md#path-a--copy-state-out-of-hcp) if the old
  state can still be read, otherwise [Path B](migration-guide.md#path-b--rebuild-state-by-import).
  End with a plan that reports no changes. Make the audit part of the migration's exit criteria.

### 2. State copied for roots whose code is not on the default branch

- **Why.** State objects are copied in bulk from a list of workspaces. Some roots exist only on a
  feature branch, or were deleted from the default branch, so nothing points at the copied object
  while the resources behind it are live.
- **Detect.** The audit lists them under "state, no root". Compare with the cloud inventory to see
  whether live resources match.
- **Fix.** Find the branch or commit that holds the code and merge it, or recreate the root and
  import it. Do not delete the state object: it is the only record of those resources.

### 3. A removed root whose state still holds HCP organisation resources

- **Why.** A root that manages the HCP organisation itself with the `tfe` provider (teams,
  workspaces, memberships) looks unnecessary after the move and gets deleted, while its state, still
  full of those resources, stays in the bucket.
- **Detect.** "State, no root" in the audit, then `terraform state list` on the object shows `tfe_*`
  resources.
- **Fix.** Decide per resource. Destroy them in HCP (restore the code, destroy, then remove the
  code), or run `terraform state rm` on them and record why. Removing the code alone
  leaves the objects in HCP, with their access.

### 4. CI installs the latest Terraform on every run

- **Why.** A setup step without a version takes whatever is newest on every run. That is the
  opposite of the advice to pause automated upgrades.
- **Detect.** Search the workflows for the setup step and check that every one names a version.
  `scripts/check-action-pins.sh` covers action refs; the Terraform version needs its own check.
- **Fix.** Pin one version in one file (`.terraform-version` here) and install it with
  `scripts/install-terraform.sh`, which verifies the checksum and signature. Let a reviewed
  Renovate pull request change it.

### 5. Lock files with one platform hash, and CI init without `-lockfile=readonly`

- **Why.** Lock files generated on one developer platform carry hashes for that platform only.
  Runners on another platform add their own, and with a plain `init` the lock file changes in CI
  without anyone noticing.
- **Detect.** `scripts/check-lockfiles.sh` regenerates each lock file for five platforms and compares.
  `init -lockfile=readonly` fails when the file would change.
- **Fix.** `make lock` writes hashes for all five platforms. CI runs `init -lockfile=readonly`
  and a `git diff --exit-code` on the lock files ([tests/70_ci_guards.sh](../tests/70_ci_guards.sh)).

### 6. A state bucket built for convenience, not for state

- **Why.** A bucket created in a hurry usually gets the account defaults: SSE-S3 rather than a
  customer-managed KMS key, no deny on deleting state, broad CI roles in its allowlist and no S3 data
  events. Each of these widens who can read or delete state, or hides who did.
- **Detect.** Review the bucket policy and encryption settings against `bootstrap/policy.tf` here,
  and check the trail's event selectors for S3 data events on the bucket.
- **Fix.** Use SSE-KMS and require it in the policy. Deny state deletion except for a break-glass role.
  Allow only per-stack plan and apply roles, scoped to their key prefix. Turn on S3 data events
  for the bucket, so that state reads show up in CloudTrail (this has a cost; scope it to this bucket).

## Order of work

- Run the audit before and after every batch of roots, and treat any entry in either list as a blocker.
- Pin Terraform, providers and actions on day one, with lock files for all platforms and read-only init in CI.
- Build the bucket with its hardening (KMS, delete deny, per-stack roles, data events) before copying any state.
- Move modules off the private registry first, since a registry outage blocks every root at once.
- Rehearse one Path A and one Path B on a throwaway stack, and write the rollback steps down before the first real move.
