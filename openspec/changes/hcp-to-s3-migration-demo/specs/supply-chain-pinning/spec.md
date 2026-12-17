# Spec Delta

## Purpose

Keeps the Terraform toolchain and providers pinned and verified so that a compromised release channel
or an unreviewed upgrade cannot silently change what runs against the infrastructure.

## ADDED Requirements

### Requirement: Committed multi-platform provider lock file
Every stack and the bootstrap MUST commit a `.terraform.lock.hcl` containing hashes for
`linux_amd64`, `linux_arm64`, `darwin_amd64`, `darwin_arm64` and `windows_amd64`.

#### Scenario: Lock file covers all platforms
- **WHEN** the lock-file check script inspects each committed `.terraform.lock.hcl`
- **THEN** every provider entry carries `h1:` hashes for all five platforms

### Requirement: CI treats the lock file as read-only
CI MUST initialise every root module with `terraform init -lockfile=readonly`, so a provider whose
checksum is missing from or differs from the lock file fails the job.

#### Scenario: Tampered hash fails init
- **WHEN** a provider hash in `.terraform.lock.hcl` is altered and CI runs init
- **THEN** init fails with a checksum mismatch and no plan is produced

#### Scenario: Lock file not rewritten in CI
- **WHEN** CI finishes init and plan
- **THEN** `git diff --exit-code -- '**/.terraform.lock.hcl'` exits 0

### Requirement: Pinned and verified Terraform binary
The Terraform version MUST be pinned in one place, and the install script MUST verify the downloaded
archive against the release SHA256SUMS and the SHA256SUMS GPG signature against HashiCorp's
published key before use.

#### Scenario: Bad checksum rejected
- **WHEN** the downloaded archive's SHA-256 does not match SHA256SUMS
- **THEN** the script exits non-zero and does not install the binary

#### Scenario: Bad signature rejected
- **WHEN** the SHA256SUMS signature does not verify against the pinned key fingerprint
- **THEN** the script exits non-zero and does not install the binary

### Requirement: CI dependencies pinned by digest
Every third-party GitHub Action MUST be referenced by full commit SHA, and container images used in
CI MUST be pinned by tag and digest.

#### Scenario: Unpinned action detected
- **WHEN** a workflow references an action by tag or branch only
- **THEN** the pinning check fails the CI job

### Requirement: Toolchain upgrades need manual approval
The dependency-update configuration MUST open Terraform, provider and action upgrades only as pull
requests that require manual approval and MUST NOT automerge them.

#### Scenario: Provider bump not automerged
- **WHEN** the update bot proposes a new hashicorp/aws version
- **THEN** the pull request is created without automerge and its lock-file change is visible for review

### Requirement: Registry-independent initialisation
The repository SHALL provide a way to build a local provider mirror and initialise every stack from
it with no network access to the Terraform Registry.

#### Scenario: Init from mirror offline
- **WHEN** the mirror has been built and init runs with registry access blocked
- **THEN** init succeeds using the mirror and the lock-file hashes still match
