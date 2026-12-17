# IAM roles for state access (hardened after the 2026-12-17 security review):
#   hcps3-plan-<stack>   read-only: its own state and the states it consumes; writes nothing
#   hcps3-apply-<stack>  read/write its own prefix; CI trust pinned to GitHub environment <stack>-apply
#   break-glass          own principals (never account root, never GitHub), optional MFA, cannot
#                        delete the bucket or touch the state key's lifecycle or policy
# The bucket policy (policy.tf) still applies on top: only the break-glass role can delete state objects.
# State access is not enough to plan or apply: plan roles also get a scoped inline read policy for
# their stack (infra-read) plus optional plan_policy_arns, and apply roles get apply_policy_arns
# (nothing by default; see examples/iam/).

variable "stacks" {
  description = "Stack names. Each stack keeps its state under <stack>/ and gets an hcps3-apply-<stack> role."
  type        = list(string)
  default     = ["network", "app"]

  validation {
    condition     = alltrue([for s in var.stacks : can(regex("^[a-z0-9-]+$", s))])
    error_message = "Stack names may contain only lowercase letters, digits and hyphens (they become state prefixes, role names and bucket policy Sids)."
  }
}

variable "trusted_principal_arns" {
  description = "Principals allowed to assume the roles. An empty list means the root of the current account."
  type        = list(string)
  default     = []
}

variable "remote_state_reads" {
  description = "Stack => stacks whose state it may read (terraform_remote_state). Read-only."
  type        = map(list(string))
  default     = { app = ["network"] }
}

variable "github_repository" {
  description = "owner/repo allowed to assume the plan roles (pull requests) and the apply roles (GitHub environment <stack>-apply) through GitHub OIDC. Null disables the web identity trust."
  type        = string
  default     = null
}

variable "github_oidc_provider_arn" {
  description = "ARN of the account's existing token.actions.githubusercontent.com OIDC provider (one per account, not created here). Required when github_repository is set."
  type        = string
  default     = null

  validation {
    condition     = var.github_repository == null || var.github_oidc_provider_arn != null
    error_message = "github_oidc_provider_arn is required when github_repository is set."
  }
}

variable "break_glass_principal_arns" {
  description = "Principals allowed to assume the break-glass role. Required: there is deliberately no fallback to the account root, and GitHub is never trusted."
  type        = list(string)

  validation {
    condition     = length(var.break_glass_principal_arns) > 0
    error_message = "break_glass_principal_arns needs at least one principal; the break-glass role never falls back to the account root."
  }
}

variable "break_glass_require_mfa" {
  description = "Require aws:MultiFactorAuthPresent for assuming the break-glass role. Set false only where STS has no MFA (the Floci emulator)."
  type        = bool
  default     = true
}

# Infrastructure permissions. The policies above only cover the state bucket; a role that plans or
# applies a stack also has to read (plan) or change (apply) the stack's resources.
variable "stack_environments" {
  description = "Environments the stacks are deployed to (dev, prod, ...). The plan roles' infrastructure reads are scoped to the resource names of these environments (hcps3-<env>-..., /hcps3-<env>/...)."
  type        = list(string)
  default     = ["dev"]
}

variable "plan_policy_arns" {
  description = "Stack => extra managed policy ARNs for hcps3-plan-<stack>. Empty by default: each plan role gets a scoped inline read policy for the resources its stack refreshes (network, app). Opt in to something broad such as AWS ReadOnlyAccess only for stacks without a built-in read policy; it lets a pull request read every bucket and parameter the policy covers (state of other stacks stays denied)."
  type        = map(list(string))
  default     = {}
}

variable "apply_policy_arns" {
  description = "Stack => policy ARNs attached to hcps3-apply-<stack> so an apply can create and change the stack's resources. Empty by default: grant infrastructure permissions explicitly, per stack and as narrow as the stack needs. examples/iam/<stack>-apply.json is a starting point for the two demo stacks."
  type        = map(list(string))
  default     = {}

  validation {
    condition     = alltrue([for s in keys(var.apply_policy_arns) : contains(var.stacks, s)])
    error_message = "apply_policy_arns has a key that is not in var.stacks."
  }
}

data "aws_partition" "current" {}

locals {
  # One attachment per (stack, policy): "<stack>|<arn>" keys are known at plan time.
  plan_attachments = merge([
    for s, arns in var.plan_policy_arns : { for a in arns : "${s}|${a}" => { stack = s, arn = a } } if contains(var.stacks, s)
  ]...)

  # What a plan of each demo stack refreshes, scoped to the names of var.stack_environments.
  arn_prefix = "arn:${data.aws_partition.current.partition}"
  account_id = data.aws_caller_identity.current.account_id
  app_params = [for e in var.stack_environments : "${local.arn_prefix}:ssm:${var.region}:${local.account_id}:parameter/hcps3-${e}/app/*"]
  plan_reads = {
    network = [
      { sid = "DescribeNetwork", actions = ["ec2:Describe*"], resources = ["*"], conditions = [] },
    ]
    app = [
      {
        sid        = "ReadArtifactBuckets"
        actions    = ["s3:ListBucket", "s3:GetBucket*", "s3:Get*Configuration"]
        resources  = [for e in var.stack_environments : "${local.arn_prefix}:s3:::hcps3-${e}-app-*"]
        conditions = []
      },
      { sid = "DescribeParameters", actions = ["ssm:DescribeParameters"], resources = ["*"], conditions = [] },
      {
        sid        = "ReadOwnParameters"
        actions    = ["ssm:GetParameter", "ssm:GetParameters", "ssm:ListTagsForResource"]
        resources  = local.app_params
        conditions = []
      },
      {
        # SecureString refresh (GetParameter WithDecryption): only through SSM, only for these parameters.
        sid       = "DecryptParametersViaSsm"
        actions   = ["kms:Decrypt"]
        resources = ["${local.arn_prefix}:kms:${var.region}:${local.account_id}:key/*"]
        conditions = [
          { test = "StringEquals", variable = "kms:ViaService", values = ["ssm.${var.region}.amazonaws.com"] },
          { test = "ArnLike", variable = "kms:EncryptionContext:PARAMETER_ARN", values = local.app_params },
        ]
      },
      {
        sid        = "ReadTaskRole"
        actions    = ["iam:GetRole", "iam:GetRolePolicy", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies"]
        resources  = [for e in var.stack_environments : "${local.arn_prefix}:iam::${local.account_id}:role/hcps3-${e}-app-*"]
        conditions = []
      },
    ]
  }
  # Objects a stack's plan and apply roles may read: everything under its own prefix plus the state
  # of each stack it consumes. Enforced as an allowlist by the bucket policy (StateReadAllowlist).
  readable_state = {
    for s in var.stacks : s => concat(
      ["${local.bucket_arn}/${s}/*"],
      [for o in lookup(var.remote_state_reads, s, []) : "${local.bucket_arn}/${o}/*/terraform.tfstate"],
    )
  }
  apply_attachments = merge([
    for s, arns in var.apply_policy_arns : { for a in arns : "${s}|${a}" => { stack = s, arn = a } }
  ]...)

  trusted_arns = length(var.trusted_principal_arns) > 0 ? var.trusted_principal_arns : ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
  use_github   = var.github_repository != null
  bucket_arn   = aws_s3_bucket.state.arn
  role_tags    = { Component = "state-access" }
}

# --- trust policies ----------------------------------------------------------------------------

data "aws_iam_policy_document" "trust_principals" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = local.trusted_arns
    }
  }
}

# Plan roles: humans/principals plus pull-request tokens of the repository.
data "aws_iam_policy_document" "trust_plan" {
  source_policy_documents = [data.aws_iam_policy_document.trust_principals.json]

  dynamic "statement" {
    for_each = local.use_github ? [1] : []
    content {
      sid     = "GitHubPullRequests"
      actions = ["sts:AssumeRoleWithWebIdentity"]
      principals {
        type        = "Federated"
        identifiers = [var.github_oidc_provider_arn]
      }
      condition {
        test     = "StringEquals"
        variable = "token.actions.githubusercontent.com:aud"
        values   = ["sts.amazonaws.com"]
      }
      condition {
        test     = "StringEquals"
        variable = "token.actions.githubusercontent.com:sub"
        values   = ["repo:${var.github_repository}:pull_request"]
      }
    }
  }
}

# Apply roles: one document per stack, pinned to that stack's GitHub environment. StringEquals, not
# StringLike: no wildcard can widen the match to another environment.
data "aws_iam_policy_document" "trust_apply" {
  for_each                = toset(var.stacks)
  source_policy_documents = [data.aws_iam_policy_document.trust_principals.json]

  dynamic "statement" {
    for_each = local.use_github ? [1] : []
    content {
      sid     = "GitHubEnvironment"
      actions = ["sts:AssumeRoleWithWebIdentity"]
      principals {
        type        = "Federated"
        identifiers = [var.github_oidc_provider_arn]
      }
      condition {
        test     = "StringEquals"
        variable = "token.actions.githubusercontent.com:aud"
        values   = ["sts.amazonaws.com"]
      }
      condition {
        test     = "StringEquals"
        variable = "token.actions.githubusercontent.com:sub"
        values   = ["repo:${var.github_repository}:environment:${each.key}-apply"]
      }
    }
  }
}

# Break-glass: only its own principals, never GitHub, MFA when enabled.
data "aws_iam_policy_document" "trust_break_glass" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = var.break_glass_principal_arns
    }

    dynamic "condition" {
      for_each = var.break_glass_require_mfa ? [1] : []
      content {
        test     = "Bool"
        variable = "aws:MultiFactorAuthPresent"
        values   = ["true"]
      }
    }
  }
}

# --- permission policies -----------------------------------------------------------------------

# Plan: read-only. It reads its own stack's state and the states it consumes through
# terraform_remote_state, and writes nothing, not even lock objects.
#
# PR plans must run `terraform plan -lock=false`: this role cannot create or delete
# <key>.tflock objects. That is deliberate: an untrusted pull request must not be able to delete
# the lock an apply holds. Because nothing is written, only kms:Decrypt is granted.
data "aws_iam_policy_document" "plan" {
  for_each = toset(var.stacks)

  statement {
    sid       = "ListBucket"
    actions   = ["s3:ListBucket"]
    resources = [local.bucket_arn]
  }
  statement {
    sid     = "ReadOwnAndRemoteState"
    actions = ["s3:GetObject"]
    resources = [
      for s in distinct(concat([each.key], lookup(var.remote_state_reads, each.key, []))) :
      "${local.bucket_arn}/${s}/*/terraform.tfstate"
    ]
  }
  statement {
    sid       = "DecryptState"
    actions   = ["kms:Decrypt"]
    resources = [aws_kms_key.state.arn]
  }
}

# Apply: read/write its own prefix (versions included, for rollback), delete only its lock objects,
# read-only on consumed stacks.
# ListBucket is not narrowed by s3:prefix: Terraform's workspace listing and S3 conditional
# writes issue list calls whose prefix is not always <stack>/, and a prefix condition would turn
# those into AccessDenied. Listing exposes key names only; object access stays prefix-bound.
data "aws_iam_policy_document" "apply" {
  for_each = toset(var.stacks)

  statement {
    sid       = "ListBucket"
    actions   = ["s3:ListBucket"]
    resources = [local.bucket_arn]
  }
  statement {
    sid       = "OwnPrefixReadWrite"
    actions   = ["s3:GetObject", "s3:GetObjectVersion", "s3:PutObject"]
    resources = ["${local.bucket_arn}/${each.key}/*"]
  }
  # Rollback of its own stack (scripts/state-rollback.sh): list the versions under <stack>/ and copy
  # an older one over the current key. Deleting versions stays break-glass only (bucket policy).
  statement {
    sid       = "OwnPrefixVersions"
    actions   = ["s3:ListBucketVersions"]
    resources = [local.bucket_arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${each.key}/*"]
    }
  }
  statement {
    sid       = "OwnLocksDelete"
    actions   = ["s3:DeleteObject"]
    resources = ["${local.bucket_arn}/${each.key}/*.tflock"]
  }
  dynamic "statement" {
    for_each = length(lookup(var.remote_state_reads, each.key, [])) > 0 ? [1] : []
    content {
      sid       = "RemoteStateReads"
      actions   = ["s3:GetObject"]
      resources = [for s in var.remote_state_reads[each.key] : "${local.bucket_arn}/${s}/*/terraform.tfstate"]
    }
  }
  statement {
    sid       = "StateKey"
    actions   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"]
    resources = [aws_kms_key.state.arn]
  }
}

# Break-glass: restore or remove state versions, nothing destructive
# for the bucket or the key. The explicit denies hold even if a later edit widens the allows.
data "aws_iam_policy_document" "break_glass" {
  statement {
    sid = "StateObjects"
    actions = [
      "s3:GetObject",
      "s3:GetObjectVersion",
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:DeleteObjectVersion",
    ]
    resources = ["${local.bucket_arn}/*"]
  }
  statement {
    sid = "BucketRecovery"
    actions = [
      "s3:ListBucket",
      "s3:ListBucketVersions",
      "s3:GetBucketLocation",
      "s3:GetBucketVersioning",
      "s3:GetEncryptionConfiguration",
      "s3:GetBucketPolicy",
    ]
    resources = [local.bucket_arn]
  }
  statement {
    sid       = "StateKeyUse"
    actions   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey", "kms:DescribeKey"]
    resources = [aws_kms_key.state.arn]
  }
  statement {
    sid       = "DenyKeyDestruction"
    effect    = "Deny"
    actions   = ["kms:ScheduleKeyDeletion", "kms:PutKeyPolicy", "kms:DisableKey", "kms:DeleteAlias"]
    resources = [aws_kms_key.state.arn, aws_kms_alias.state.arn]
  }
  statement {
    sid       = "DenyBucketDeletion"
    effect    = "Deny"
    actions   = ["s3:DeleteBucket"]
    resources = [local.bucket_arn]
  }
}

# Plan: read the stack's own resources so a refresh works. Separate from the state policy above.
data "aws_iam_policy_document" "plan_infra" {
  for_each = { for s in var.stacks : s => local.plan_reads[s] if contains(keys(local.plan_reads), s) }

  dynamic "statement" {
    for_each = each.value
    content {
      sid       = statement.value.sid
      actions   = statement.value.actions
      resources = statement.value.resources
      dynamic "condition" {
        for_each = statement.value.conditions
        content {
          test     = condition.value.test
          variable = condition.value.variable
          values   = condition.value.values
        }
      }
    }
  }
}

# --- roles -------------------------------------------------------------------------------------

resource "aws_iam_role" "plan" {
  for_each             = toset(var.stacks)
  name                 = "hcps3-plan-${each.key}"
  assume_role_policy   = data.aws_iam_policy_document.trust_plan.json
  max_session_duration = 3600
  tags                 = merge(local.role_tags, { Role = "plan", StateStack = each.key })
}

resource "aws_iam_role_policy" "plan" {
  for_each = toset(var.stacks)
  name     = "state-plan"
  role     = aws_iam_role.plan[each.key].id
  policy   = data.aws_iam_policy_document.plan[each.key].json
}

resource "aws_iam_role" "apply" {
  for_each             = toset(var.stacks)
  name                 = "hcps3-apply-${each.key}"
  assume_role_policy   = data.aws_iam_policy_document.trust_apply[each.key].json
  max_session_duration = 3600
  tags                 = merge(local.role_tags, { Role = "apply", StateStack = each.key })
}

resource "aws_iam_role_policy" "apply" {
  for_each = toset(var.stacks)
  name     = "state-apply"
  role     = aws_iam_role.apply[each.key].id
  policy   = data.aws_iam_policy_document.apply[each.key].json
}

resource "aws_iam_role" "break_glass" {
  name                 = var.break_glass_role_name
  assume_role_policy   = data.aws_iam_policy_document.trust_break_glass.json
  max_session_duration = 3600
  tags                 = merge(local.role_tags, { Role = "break-glass" })
}

resource "aws_iam_role_policy" "break_glass" {
  name   = "state-break-glass"
  role   = aws_iam_role.break_glass.id
  policy = data.aws_iam_policy_document.break_glass.json
}

# --- infrastructure permissions ----------------------------------------------------------------

resource "aws_iam_role_policy" "plan_infra" {
  for_each = data.aws_iam_policy_document.plan_infra
  name     = "infra-read"
  role     = aws_iam_role.plan[each.key].name
  policy   = each.value.json
}

resource "aws_iam_role_policy_attachment" "plan" {
  for_each   = local.plan_attachments
  role       = aws_iam_role.plan[each.value.stack].name
  policy_arn = each.value.arn
}

resource "aws_iam_role_policy_attachment" "apply" {
  for_each   = local.apply_attachments
  role       = aws_iam_role.apply[each.value.stack].name
  policy_arn = each.value.arn
}
