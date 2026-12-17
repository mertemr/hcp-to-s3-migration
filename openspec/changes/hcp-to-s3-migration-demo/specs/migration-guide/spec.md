# Spec Delta

## Purpose

The published English documentation that walks a team from HCP Terraform to the S3 backend and through
the post-incident clean-up, kept accurate by running its commands in CI.

## ADDED Requirements

### Requirement: Incident context cited to its source
The README MUST describe the HCP Terraform incident only with facts stated in HCSEC-2026-64, each with
its date, and MUST link the bulletin.

#### Scenario: Every incident claim is sourced
- **WHEN** a reviewer compares the README's incident section with the bulletin
- **THEN** each date and claim appears in the bulletin and the bulletin URL is linked

### Requirement: Quickstart runs end to end locally
The README quickstart SHALL bring up the local emulator, bootstrap the bucket and run Path A and
Path B, and each command it lists MUST succeed on a clean clone with Docker and the pinned Terraform.

#### Scenario: Fresh clone
- **WHEN** the quickstart commands run in order on a clean clone
- **THEN** every command exits 0 and both paths end with a plan reporting no changes

### Requirement: Workspace concept mapping
The guide SHALL map each HCP Terraform workspace concept (workspace, variables, sensitive variables,
variable sets, run triggers, remote runs, state versions) to its replacement in this setup.

#### Scenario: Sensitive variable has a home
- **WHEN** a reader looks up where a sensitive HCP workspace variable goes
- **THEN** the guide names SSM Parameter Store or Secrets Manager and shows how the stack reads it

### Requirement: CI workflow with OIDC
The repository SHALL ship a GitHub Actions workflow that plans on pull requests and applies on the
default branch using OIDC role assumption, with no long-lived AWS keys in secrets.

#### Scenario: No static credentials
- **WHEN** the workflow files and documented repository secrets are inspected
- **THEN** no `AWS_ACCESS_KEY_ID` or `AWS_SECRET_ACCESS_KEY` is referenced and AWS access uses `aws-actions/configure-aws-credentials` with a role ARN

#### Scenario: Plan uses the read-only role
- **WHEN** the workflow runs for a pull request
- **THEN** it assumes the stack's plan role, not an apply role, and runs `terraform plan -lock=false`

#### Scenario: Apply bound to its environment
- **WHEN** the workflow applies a stack on the default branch
- **THEN** the job runs in the GitHub environment `<stack>-apply` and assumes only that stack's apply role

### Requirement: Post-incident checklist
The guide SHALL contain a checklist covering HCP token revocation, removal of `TF_TOKEN_*` values,
rotation of credentials stored as HCP variables (marked as the authors' precaution), audit-log export
before 2026-12-28, and a deliberate auto-apply decision.

#### Scenario: Precaution labelled
- **WHEN** a reader reaches the credential-rotation item
- **THEN** it states that HashiCorp did not require it and that it is recommended by this guide

### Requirement: IOC search queries
The guide SHALL provide CloudTrail (Athena) queries that search for the IP addresses and domains
listed as indicators of compromise in HCSEC-2026-64, written in defanged form in prose.

#### Scenario: Query covers every IOC
- **WHEN** the IOC list in the guide is compared with the bulletin
- **THEN** every listed IP and domain appears in a query and in the defanged prose list

### Requirement: Return-to-HCP checklist
The guide SHALL state the conditions and the steps for moving a stack back to HCP Terraform.

#### Scenario: Reverse path documented
- **WHEN** a reader decides to return a stack to HCP Terraform
- **THEN** the guide gives the backend change and state upload steps and the checks before the first remote run

### Requirement: Common pitfalls
The repository SHALL include a generic list of choices that hold up and pitfalls of a bulk migration,
each pitfall with how it is detected and what fixes it, and MUST NOT describe a specific organisation,
its people, accounts, repositories, buckets, counts or findings.

#### Scenario: No private identifiers
- **WHEN** the private-identifier check runs with the maintainer's local denylist
- **THEN** no tracked file contains any denylisted term

#### Scenario: Gap has a remedy
- **WHEN** a reader looks at any pitfall
- **THEN** it states why it happened, how it is detected and what fixes it
