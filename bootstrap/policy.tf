# Bucket policy: three guardrails that hold even for principals whose IAM policies allow s3:*.

data "aws_caller_identity" "current" {}

variable "bucket_admin_principal_arns" {
  description = "Principals (role or user ARNs, as aws:PrincipalArn reports them) allowed to change the bucket itself: policy, versioning, lifecycle, public access block, deletion. Empty means the principal running the bootstrap, so `make bootstrap` can keep managing the policy. Pin this explicitly in CI (for example the role your pipeline assumes)."
  type        = list(string)
  default     = []
}

# Only when the bootstrap caller is an assumed role and no admin principals are pinned.
data "aws_iam_role" "caller" {
  count = local.caller_role_name != null && length(var.bucket_admin_principal_arns) == 0 ? 1 : 0
  name  = local.caller_role_name
}

locals {
  # The break-glass exception is pinned to the managed role's unique id (aws:userid is
  # "<unique_id>:<session>" for an assumed role), taken from the resource, not rebuilt from a name.
  # An ARN match alone is weaker: on AWS a role deleted and recreated under the same name has the
  # same ARN but a new unique id, so it would still match the ARN. Floci evaluates aws:userid for
  # assumed roles (probed), so the pin runs locally too. Also restrict iam:CreateRole for the
  # break-glass role name to the people who may create that role.
  break_glass_userid = "${aws_iam_role.break_glass.unique_id}:*"

  # aws:PrincipalArn for an assumed role is the role ARN (with its path), not the sts assumed-role
  # session ARN GetCallerIdentity returns. The session ARN drops the path (SSO roles live under
  # /aws-reserved/sso.amazonaws.com/...), so the role is looked up by name to get its real ARN.
  caller_arn       = data.aws_caller_identity.current.arn
  caller_role_name = try(regex("^arn:[^:]+:sts::[0-9]+:assumed-role/([^/]+)/[^/]+$", local.caller_arn)[0], null)
  # Unused (and not looked up) when bucket_admin_principal_arns is set.
  caller_principal_arn = (
    local.caller_role_name == null ? local.caller_arn : one(data.aws_iam_role.caller[*].arn)
  )
  bucket_admin_arns = length(var.bucket_admin_principal_arns) > 0 ? var.bucket_admin_principal_arns : [local.caller_principal_arn]

  # Accepted values of the SSE-KMS key id header: the key ARN, the alias ARN, and the bare alias
  # name that Terraform's s3 backend sends for kms_key_id = "alias/...".
  allowed_kms_key_ids = [aws_kms_key.state.arn, aws_kms_alias.state.arn, aws_kms_alias.state.name]
}

data "aws_iam_policy_document" "state_bucket" {
  # Refuse every request that does not use TLS.
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.state.arn,
      "${aws_s3_bucket.state.arn}/*",
    ]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  # Refuse uploads that do not ask for SSE-KMS (a missing header counts as "not equal").
  statement {
    sid       = "DenyUnencryptedPut"
    effect    = "Deny"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.state.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "StringNotEquals"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["aws:kms"]
    }
  }

  # Pin the KMS key: a PUT naming any other key is refused. StringNotEqualsIfExists lets a PUT
  # without the key id header through this statement (the bucket default key then applies); the
  # statement above still requires aws:kms.
  statement {
    sid       = "DenyOtherKmsKey"
    effect    = "Deny"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.state.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "StringNotEqualsIfExists"
      variable = "s3:x-amz-server-side-encryption-aws-kms-key-id"
      values   = local.allowed_kms_key_ids
    }
  }

  # Bucket configuration is denied by pattern, so an action AWS adds later is refused by default
  # instead of slipping past a list. Only the bucket admins are exempt; break-glass is not, and it
  # cannot write the bucket policy either (rewriting it would drop every other deny). Emergency
  # policy repair is therefore a bucket-admin action: re-run `make bootstrap` as an admin principal.
  # Every Put*Configuration action is bucket-level (lifecycle, replication, encryption, inventory,
  # intelligent-tiering, object lock, ...) and none is an object write, so the Terraform backend
  # (PutObject / GetObject / DeleteObject on objects) is untouched. The Put*Configuration and
  # PutBucket* patterns overlap on purpose; the named actions document the ones that matter most.
  statement {
    sid    = "DenyBucketAdmin"
    effect = "Deny"
    actions = [
      "s3:PutBucket*",    # policy, ACL, logging, CORS, website, ownership controls, versioning, ...
      "s3:DeleteBucket*", # the bucket itself, its policy, website, ...
      "s3:Put*Configuration",
      "s3:PutReplicationConfiguration",
      "s3:PutEncryptionConfiguration",
      "s3:PutBucketPolicy",
      "s3:PutBucketVersioning",
      "s3:PutBucketObjectLockConfiguration",
      "s3:PutBucketPublicAccessBlock", # also gates DeletePublicAccessBlock: IAM has no separate delete action
    ]
    resources = [aws_s3_bucket.state.arn]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "ArnNotEquals"
      variable = "aws:PrincipalArn"
      values   = local.bucket_admin_arns
    }
  }

  # Object ACLs: nothing the state backend needs, so bucket admins only.
  statement {
    sid       = "DenyObjectAcl"
    effect    = "Deny"
    actions   = ["s3:PutObjectAcl", "s3:PutObjectVersionAcl"]
    resources = ["${aws_s3_bucket.state.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "ArnNotEquals"
      variable = "aws:PrincipalArn"
      values   = local.bucket_admin_arns
    }
  }

  # State objects can be deleted (or have a version deleted) by the break-glass role only. Lock
  # objects are named <key>.tflock, so they do not match and stay deletable by every role.
  statement {
    sid     = "DenyStateDelete"
    effect  = "Deny"
    actions = ["s3:DeleteObject", "s3:DeleteObjectVersion"]
    resources = [
      "${aws_s3_bucket.state.arn}/terraform.tfstate",
      "${aws_s3_bucket.state.arn}/*/terraform.tfstate",
    ]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "StringNotLike"
      variable = "aws:userid"
      values   = [local.break_glass_userid]
    }
  }
}

# Reads are an allowlist per stack: a stack's plan and apply roles get no object in this bucket
# outside their own prefix and the states they consume, whatever identity policy is attached to
# them later (ReadOnlyAccess, AmazonS3ReadOnlyAccess, a wildcard). This covers stacks added later,
# the bootstrap state and any key at the bucket root. It lives here and not in the role policies
# because NotResource in an identity policy would also deny every other bucket in the account.
data "aws_iam_policy_document" "state_read_allowlist" {
  source_policy_documents = [data.aws_iam_policy_document.state_bucket.json]

  dynamic "statement" {
    for_each = toset(var.stacks)
    content {
      sid           = "StateReadAllowlist${replace(title(replace(statement.key, "-", " ")), " ", "")}"
      effect        = "Deny"
      actions       = ["s3:GetObject*"]
      not_resources = local.readable_state[statement.key]

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      condition {
        test     = "ArnEquals"
        variable = "aws:PrincipalArn"
        values   = [aws_iam_role.plan[statement.key].arn, aws_iam_role.apply[statement.key].arn]
      }
    }
  }
}

resource "aws_s3_bucket_policy" "state" {
  bucket = aws_s3_bucket.state.id
  policy = data.aws_iam_policy_document.state_read_allowlist.json

  # Apply the policy last: after the public access block (S3 can reject it while the block is
  # pending), and after versioning, default encryption and ownership controls, so the bucket is never
  # locked down by its policy before those are in place (the policy denies later changes to them by
  # anyone but the bucket admins).
  depends_on = [
    aws_s3_bucket_public_access_block.state,
    aws_s3_bucket_versioning.state,
    aws_s3_bucket_server_side_encryption_configuration.state,
    aws_s3_bucket_ownership_controls.state,
  ]
}
