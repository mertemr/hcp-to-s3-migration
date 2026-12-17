# Proposal

## Why

On 2026-12-05 HashiCorp detected malicious activity in its CI systems; on 2026-12-09 it announced
unauthorized access within the HCP Terraform environment and suspended the service, which was fully
restored on 2026-12-15 (HCSEC-2026-64,
https://discuss.hashicorp.com/t/hcsec-2026-64-security-update-regarding-hashicorp-ci-systems-updated-december-15-2026/78844).
Teams whose state and runs lived only in HCP Terraform could not plan or apply for about a week.
This repository is a public, runnable reference for moving that state to a self-owned S3 backend,
rebuilding it with `import` blocks when the old state is unreachable, and hardening the result.

## What Changes

- New public repository `hcp-to-s3-migration` (GitHub, public), all documentation in English.
- `bootstrap/`: a hardened S3 state bucket (SSE-KMS, versioning, public access blocked, TLS-only and
  encrypted-PUT-only bucket policy, `DeleteObject` reserved for a break-glass role) plus least-privilege
  plan (read-only) and apply (read/write, per key prefix, including `.tflock`) IAM roles.
- `stacks/network`, `stacks/app`: example infrastructure standing in for HCP workspaces, using
  `backend "s3"` partial configuration with `use_lockfile = true` (no DynamoDB) and keys
  `<stack>/<env>/terraform.tfstate`; partial config in `envs/<env>.s3.tfbackend`.
- Path A (HCP reachable): `state pull` → lineage/serial check → switch backend → `state push` →
  `plan -refresh-only` and `plan` must show no changes. The demo simulates HCP with a local state;
  a separate script runs the real HCP commands when `TF_TOKEN_app_terraform_io` is set.
- Path B (HCP unreachable or state lost): state rebuilt from hand-written `import {}` blocks, a
  `for_each` bulk import, and a `plan -generate-config-out` walkthrough; result must plan clean.
- Supply chain: committed multi-platform `.terraform.lock.hcl`, CI runs `init -lockfile=readonly`;
  Terraform binary verified against SHA256SUMS + GPG signature; GitHub Actions pinned by commit SHA;
  Renovate config holding Terraform/provider updates for manual approval; optional
  `terraform providers mirror` for registry-independent init.
- Docs: migration guide, HCP workspace-variable mapping (tfvars / SSM / Secrets Manager), GitHub Actions
  + OIDC plan/apply workflow, rollback via S3 object versions, post-incident checklist (token
  revocation, credential rotation, IOC CloudTrail/Athena queries, audit-log export before 2026-12-28,
  deliberate auto-apply re-enable), and a "when to go back to HCP" checklist.
- Everything runs locally against the Floci AWS emulator (`compose.yaml`, `Makefile`) and in CI.

## Capabilities

### New Capabilities

- `state-backend`: the S3 state bucket, its locking, key layout, encryption and access policy.
- `state-migration`: moving state out of HCP Terraform (Path A) and rebuilding it by import (Path B).
- `supply-chain-pinning`: provider lock file, Terraform binary verification, pinned CI dependencies.
- `migration-guide`: the published documentation and incident checklist, kept runnable by CI.

### Modified Capabilities

None (new repository).

## Decisions

- Runnable demo against a local emulator, not docs only. Rejected: docs + sample code (untested
  claims), docs only.
- English only. Rejected: English + Turkish README, Turkish only.
- Public GitHub repository created with `gh` when the build finishes. Rejected: local first, private.
- Security hardening is in scope (user, 2026-12-17), with the incident facts cited to HCSEC-2026-64.
- Tier `critical`: public, security advice, cannot be recalled once read.

**Agent's calls**

- Standalone repo; `aws-platform-starter` is a pattern source only (partial backend config, Floci).
- `use_lockfile = true` rather than DynamoDB locking — native S3 locking exists since Terraform 1.10.
- Path A uses `state pull`/`state push` because `terraform init -migrate-state` does not migrate out
  of a `cloud` block.
- Credential rotation for secrets stored as HCP workspace variables is presented as the authors'
  precaution, not as HashiCorp guidance (the bulletin does not ask customers to rotate).
- openspec artifacts written in English to match the public repository.

**Assumptions (unconfirmed)**

- Floci supports S3 conditional writes (`If-None-Match`) needed by `use_lockfile`, and enforces IAM
  for the plan-role write denial. Task 1.2 checks this; if not, CI switches to MinIO for S3 and the
  IAM scenario is documented as AWS-only — the user is told.
- The real-HCP script is not exercised against HCP Terraform; the README says so.

## Out of scope

OpenTofu state encryption, Terragrunt, multi-account / AWS Organizations layouts, migrating
Sentinel/OPA policies, HCP private registry modules.

**Build skills:** `migration` · `aws-iam` · `aws-storage` · `aws-deployment` · `craft:ship`

## Impact

New repository only. External dependencies: Terraform >= 1.11, hashicorp/aws ~> 6.0, Floci container
image (pinned), tflint, GitHub Actions.
