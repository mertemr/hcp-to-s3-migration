# HCP Terraform to S3 backend migration

A reference repository for moving Terraform state from HCP Terraform workspaces to an S3 bucket you
own, after HashiCorp's security bulletin HCSEC-2026-64. It contains a hardened state bucket, two ways
to move state (copy it out of HCP, or rebuild it by import), the CI and access setup that replaces
what a workspace did, and a post-incident checklist. Everything runs locally against the
Floci AWS emulator (`floci/floci`, pinned in `compose.yaml`), so the whole procedure can be tried before it
touches a real account.

## What happened

As of 2026-12-15, [HashiCorp's bulletin HCSEC-2026-64](https://discuss.hashicorp.com/t/hcsec-2026-64-security-update-regarding-hashicorp-ci-systems-updated-december-15-2026/78844)
states the following:

- 2026-12-05: HashiCorp identified potentially malicious activity in its CI systems.
- 2026-12-09: HashiCorp announced unauthorized access within the HCP Terraform environment and suspended HCP Terraform.
- 2026-12-15: HCP Terraform was fully restored. Auto-apply was turned off on all workspaces; customers
  must re-enable it at their discretion.
- Audit log retention was extended back to 2026-11-26, until 2026-12-28.
- HashiCorp advised reviewing activity logs for the listed indicators, pinning dependencies with lock
  files, using official distribution channels and temporarily avoiding automated upgrades of Terraform
  and providers.
- HashiCorp reported no evidence that published releases or its signing key were compromised.

This repository claims nothing beyond the bulletin. Read it for anything newer than the date above.

## What is in this repository

| Path | Contents |
|------|----------|
| `bootstrap/` | State bucket, KMS key, bucket policy, plan, apply and break-glass roles. Applied on local state, then migrated into its own bucket |
| `stacks/network`, `stacks/app` | Two example stacks; `app` reads `network` through `terraform_remote_state` |
| `envs/` | Backend and variable files per target (`local`, `aws`) |
| `scripts/` | Terraform installer, `tf.sh`, Path A and B, rollback, audit, lock file and pin checks |
| `recovery/` | Path B: tag-based ID discovery and `imports.tf` files |
| `examples/` | `generate-config` (import with generated config) and the OIDC deploy workflow |
| `.github/workflows/` | CI: lint, lock file and pin checks, end-to-end tests on Floci |
| `tests/` | Bash tests, one file per capability, run by `make test` |
| `docs/migration-guide.md` | Paths A and B, concept mapping, rollback, audit, CI, return to HCP |
| `docs/post-incident.md` | Token, credential and log checklist with IOC queries |
| `docs/common-pitfalls.md` | Choices that hold up and common mistakes, each with detect and fix |
| `docs/emulator-notes.md` | What Floci does and does not do |

## Quickstart

Prerequisites: Docker, bash, curl, gpg, jq and the AWS CLI v2. Terraform is installed by the first command.

```sh
make terraform                      # install the pinned Terraform into ./.bin (checksum and GPG verified)
make up                             # start Floci on 127.0.0.1:4576
make bootstrap                      # state bucket, KMS key, roles; its own state moves into the bucket
make apply STACK=network ENV=dev
make apply STACK=app ENV=dev
make test                           # the full suite; takes several minutes
make audit                          # declared state keys against objects in the bucket
make down                           # stop Floci and remove its volumes
```

`make help` lists every target. Every target talks to Floci unless `TARGET=aws` is given on the make
command line (`make plan STACK=network ENV=dev TARGET=aws`, with a warning); a `TARGET` exported in the
shell is ignored. To move state, see the [migration guide](docs/migration-guide.md):
`make path-a` copies a state file into the stack's S3 key, `make path-b` rebuilds the state by
import, and `make state-rollback` restores an earlier version.

## Security model

- **Bucket policy.** Denies unencrypted writes, writes with another KMS key, plain-HTTP requests, bucket
  and ACL changes and state deletion, with exceptions only for a break-glass role.
- **Roles.** One read-only plan role and one apply role per stack, each limited to its own key prefix.
  GitHub OIDC trusts the plan role for pull requests and the apply role only for its environment.
  Plan roles read only their stack's resources; apply roles get infrastructure permissions only from
  policies you attach (examples in `examples/iam/`).
- **Apply gate.** The environment's OIDC claim carries no branch, so the gate is the GitHub
  environment's settings: deployment branches limited to `main` and required reviewers with
  self-review prevented. Reviewers approve the job, not a saved plan; read the pull request's plan
  before merging.
- **Locking.** Native S3 lock (`use_lockfile`), no DynamoDB table.
- **Lock files.** Hashes for five platforms; CI runs `init -lockfile=readonly` and fails on a diff.
- **Installer.** `scripts/install-terraform.sh` verifies the SHA-256 sum and the GPG signature of the
  official release. Actions are pinned to a commit digest.
- **Updates.** Renovate proposes upgrades only after approval and never merges them.

Details: [migration guide](docs/migration-guide.md), [post-incident checklist](docs/post-incident.md).

## Tested locally, not on AWS

The tests run against Floci. These checks need a real AWS account and have not been run:

- A request over plain HTTP is rejected (`aws:SecureTransport`): Floci does not evaluate it. Locally the
  test only asserts that the policy statement exists.
- A write without a KMS key header falls back to the bucket default key (`StringNotEqualsIfExists`):
  Floci denies it instead. Locally every write sends the key.
- Running `make bootstrap` as an assumed role (Floci's caller is the account root).
- The GitHub OIDC workflow. Its trust policies are checked, but it has not run on GitHub.
- The example IAM policies in `examples/iam/` and the plan roles' `infra-read` policies against real
  plans and applies (Floci runs the stacks as the account root).
- The apply role listing its own stack's versions for a rollback (`s3:prefix` on
  `s3:ListBucketVersions`): Floci does not evaluate that condition. Locally the test checks the
  statement; the versioned read and the copy run.

`scripts/path-a-hcp.sh`, which downloads state through the HCP Terraform API, is tested only against a
local mock of the three endpoints. Try it on a non-critical workspace first. See
[docs/emulator-notes.md](docs/emulator-notes.md).

## Path A: the first write

With Terraform 1.15.9, `state push` and `init -migrate-state` into an empty S3 key assign a new
lineage, so the copied state would lose its history. Path A therefore makes the first write a
create-only PUT of the unchanged file and then runs `state push` without `-force` as a check. See
[the guide](docs/migration-guide.md#why-the-first-write-is-not-a-plain-state-push).

## Common pitfalls

[docs/common-pitfalls.md](docs/common-pitfalls.md) lists choices that hold up and common mistakes
when many roots move at once, each with how to detect and fix it.

## License

MIT, see [LICENSE](LICENSE).
