# Spec Delta

## Purpose

Moves Terraform state out of HCP Terraform into the S3 backend, either by copying it while HCP is
reachable (Path A) or by rebuilding it from existing infrastructure with import blocks (Path B).

## ADDED Requirements

### Requirement: Path A copies state without drift
The Path A procedure SHALL pull the workspace state, switch the stack to the S3 backend and push the
same state, after which `terraform plan` MUST report no changes.

#### Scenario: Clean migration of a simulated workspace
- **WHEN** `make path-a STACK=network ENV=dev` runs against a stack whose state came from the simulated HCP workspace
- **THEN** the S3 key holds a state with the same lineage and serial, and `terraform plan -detailed-exitcode` exits 0

### Requirement: Path A verifies pulled state before trusting it
Before pushing, the procedure MUST stop if the pulled state's lineage differs from the expected
lineage, and after pushing it MUST run `plan -refresh-only` and stop on any detected drift.

#### Scenario: Lineage mismatch aborts
- **WHEN** the pulled state's lineage does not match the lineage recorded for that workspace
- **THEN** the script exits non-zero before writing anything to S3

#### Scenario: Out-of-band change detected
- **WHEN** a resource was changed outside Terraform after the state snapshot was taken
- **THEN** the refresh-only plan reports the drift and the script exits non-zero

### Requirement: Path A against real HCP is opt-in
A script SHALL perform Path A against HCP Terraform only when `TF_TOKEN_app_terraform_io`, an
organisation and a workspace are provided, and MUST refuse to run otherwise.

#### Scenario: No token
- **WHEN** the real-HCP script runs without `TF_TOKEN_app_terraform_io`
- **THEN** it exits non-zero with a message naming the missing variable and makes no API calls

### Requirement: Path B rebuilds state by import
With no prior state, the Path B procedure SHALL recreate the state from `import {}` blocks, including
a `for_each` import over several resources, and the following `terraform plan` MUST report no changes.

#### Scenario: Lost state recovered
- **WHEN** the S3 state for `app/dev` is deleted and `make path-b STACK=app ENV=dev` runs
- **THEN** every managed resource is in state again and `terraform plan -detailed-exitcode` exits 0

#### Scenario: Import is idempotent
- **WHEN** `make path-b` runs a second time on an already-recovered state
- **THEN** the plan imports nothing and reports no changes

### Requirement: Generated configuration walkthrough
The repository SHALL include a runnable example in which `terraform plan -generate-config-out`
writes configuration for an unmanaged resource that, once kept, plans with no changes.

#### Scenario: Generate and adopt
- **WHEN** the generate-config example runs against an existing resource with only an `import` block
- **THEN** a `generated.tf` file is written and a subsequent plan reports no changes

### Requirement: Rollback from state versions
The procedure SHALL document and script restoring the previous state version from S3 object versioning.

#### Scenario: Restore previous version
- **WHEN** `make state-rollback STACK=network ENV=dev` runs after a bad push
- **THEN** the prior object version becomes current and `terraform plan` reports no changes

### Requirement: Migration completeness audit
The repository SHALL provide an audit that compares the backend keys declared in code with the state
objects in the bucket and lists keys with no state object and state objects with no root in code.

#### Scenario: Unapplied root found
- **WHEN** a root declares a key for which no state object exists
- **THEN** the audit lists it under "declared, no state" and exits non-zero

#### Scenario: Orphaned state found
- **WHEN** the bucket holds a state object that no root declares
- **THEN** the audit lists it under "state, no root" and exits non-zero

#### Scenario: Clean migration
- **WHEN** every declared key has a state object and every state object is declared
- **THEN** the audit prints that both lists are empty and exits 0
