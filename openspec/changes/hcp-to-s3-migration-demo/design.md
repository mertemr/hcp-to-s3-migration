# Design

## Context

See proposal.md for why. This is a new repository. The patterns come from the sibling repository
`aws-platform-starter`: a partial `backend "s3" {}` configuration filled in by env files, a local
backend for the first bootstrap apply followed by migrating into the bucket that apply created, and the
Floci AWS emulator on `127.0.0.1:4566` started from `compose.yaml`. HCP Terraform itself cannot run
locally, so the demo has to simulate it.

## Goals / Non-Goals

**Goals:**
- Every scenario in the specs runs from `make` against Floci on a laptop and in CI.
- The repository makes no security claim that a test or the cited bulletin does not back.

**Non-Goals:**
- Exercising real HCP Terraform in CI.
- Real AWS accounts in CI. The guide gives the AWS commands, and the emulator stands in for AWS.

## Layout

```
compose.yaml                 Floci, pinned by tag and digest
Makefile                     up, down, bootstrap, lock, mirror, path-a, path-b, state-rollback, test, lint
.terraform-version           single source of the Terraform version
bootstrap/                   bucket, KMS key, bucket policy, plan/apply/break-glass roles (local -> S3 self-migration)
stacks/network/              VPC, 2 subnets, security group
stacks/app/                  S3 bucket, SSM parameters, IAM role; reads network outputs via terraform_remote_state
envs/{local,aws}/<env>.s3.tfbackend
recovery/discover/           root module: looks up IDs by tag with data sources, outputs them as JSON
recovery/<stack>/imports.tf  import blocks (one per resource, plus one for_each import)
examples/generate-config/    import block only, used with plan -generate-config-out
scripts/                     install-terraform.sh, check-lockfiles.sh, check-action-pins.sh,
                             simulate-hcp.sh, path-a.sh, path-a-hcp.sh, path-b.sh, state-rollback.sh
tests/                       bash tests, one file per spec capability, run by `make test`
.github/workflows/           ci.yml (lint and e2e on Floci), (deploy example lives in examples/github-actions/deploy.yml so it never runs here)
renovate.json
docs/                        migration-guide.md, post-incident.md, emulator-notes.md
```

## Decisions

- **Simulating HCP for Path A.** `simulate-hcp.sh` applies a stack through an `_override.tf` that sets
  `backend "local"` under `.hcp-sim/`, and records that state's lineage in
  `.hcp-sim/<stack>-<env>.lineage`. `path-a.sh` takes its source state from a file, so the simulated
  state and a real HCP download run through the same code path.
  - Rejected: a fake TFE API server. It is too much code for a demo.
- **Real HCP download through the API, not a `cloud` block.** `path-a-hcp.sh` calls
  `GET /api/v2/workspaces/:id/current-state-version`, downloads `hosted-state-download-url` into a
  file, then hands that file to `path-a.sh`. The stacks never need a `cloud` block. Terraform cannot
  `init -migrate-state` out of one anyway.
- **Lineage check.** By default `path-a.sh` reads the expected lineage from `EXPECTED_LINEAGE` or
  from the `.lineage` file. If there is no expected value, it prints the lineage and asks the operator
  to confirm it before going on.
- **Push.** `terraform init -reconfigure -backend-config=…`, then `terraform state push <file>`.
  `push` refuses a lineage or serial conflict without `-force`, and the scripts never pass `-force`.
- **Path B IDs come from Terraform, not the AWS CLI.** `recovery/discover` uses data sources
  filtered by the `migration-demo:stack` and `migration-demo:env` tags and outputs a map. `path-b.sh`
  writes that map to `recovery.auto.tfvars.json`, copies `recovery/<stack>/imports.tf` into the stack,
  plans, applies the imports, then removes both files. The idempotency scenario runs it twice.
- **Tests use the AWS CLI v2** (pinned in CI) for the negative IAM and bucket-policy checks, assuming
  each role through STS against Floci.
- **Emulator fallback.** Task 1.2 checks whether Floci supports S3 `If-None-Match` conditional PUT,
  bucket-policy evaluation and IAM enforcement on `AssumeRole`. Each check that fails is recorded in
  `docs/emulator-notes.md`:
  - If S3 locking fails, S3 moves to MinIO (pinned by digest) in compose.
  - If an IAM or policy check fails, the matching test becomes an AWS-only test, skipped locally with a
    visible message and listed in the guide.
  - The user is told about every fallback.
- **Lock file.** `make lock` runs `terraform providers lock` with the five platforms for every root
  module. CI never runs `make lock`.
- **Terraform install.** `install-terraform.sh` takes its version from `.terraform-version` and
  downloads from releases.hashicorp.com. It runs `sha256sum -c` against the zip and
  `gpg --verify SHA256SUMS.sig SHA256SUMS` against a key whose fingerprint is pinned in the script.
  The tests feed it a corrupted zip and a corrupted signature from local fixtures.
- **Provider mirror.** `make mirror` runs `terraform providers mirror ./.mirror` and writes a CLI
  config with `provider_installation { filesystem_mirror { … } }`. The offline test sets
  `TF_CLI_CONFIG_FILE` to it and blocks the registry by pointing `registry.terraform.io` at
  `127.0.0.1` through a temporary hosts override inside a container.
- **License.** MIT.

## Risks / Trade-offs

- [Floci behaviour differs from AWS for IAM or S3 conditions] → Task 1.2 checks this first. Tests
  for behaviour Floci lacks are marked AWS-only in a visible way, never silently passed.
- [Bulletin facts change after publication] → The README quotes dates "as of 2026-12-15" and links
  the bulletin. It does not try to summarise later updates.
- [The real-HCP script breaks against the live API] → The README marks it untested in CI. It only
  reads from HCP and never writes there.
- [`-generate-config-out` output is noisy for some resources] → The example uses an SSM parameter,
  which generates cleanly.
- [Readers paste the IOC list] → The prose list is defanged. Only the Athena query string literals
  carry the plain values.

## Migration Plan

Not applicable: this is a new repository. The guide itself is the migration plan for readers. The
"return to HCP" section is its rollback.
