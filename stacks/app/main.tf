data "aws_caller_identity" "current" {}

locals {
  prefix = "hcps3-${var.environment}"

  # Floci-only settings for the remote-state read; {} on AWS. Both branches are objects with the
  # same attributes (a conditional needs consistent types), so the AWS branch is built with
  # merge() over an empty map instead.
  remote_state_local = merge(
    local.is_local ? { use_path_style = true } : {},
    local.is_local ? { skip_credentials_validation = true } : {},
    local.is_local ? { skip_requesting_account_id = true } : {},
    local.is_local ? { skip_metadata_api_check = true } : {},
    local.is_local ? { skip_region_validation = true } : {},
    local.is_local ? { endpoints = { s3 = var.aws_endpoint } } : {},
  )

  # Plain settings: a map of name -> value, one String parameter each.
  config = {
    log_level    = "info"
    feature_flag = "off"
    region       = var.region
  }
}

# Reads the network stack's outputs. Needs s3:GetObject on network/<env>/terraform.tfstate only.
data "terraform_remote_state" "network" {
  backend = "s3"
  config = merge({
    bucket = var.state_bucket
    key    = "network/${var.environment}/terraform.tfstate"
    region = var.region
  }, local.remote_state_local)
}

resource "aws_s3_bucket" "artifacts" {
  bucket = "${local.prefix}-app-artifacts-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_versioning" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# One String parameter per entry in local.config (for_each over a map: stable addresses such as
# aws_ssm_parameter.config["log_level"]).
resource "aws_ssm_parameter" "config" {
  for_each = local.config

  name  = "/${local.prefix}/app/${each.key}"
  type  = "String"
  value = each.value
}

# Value comes from the network stack's state, not from this stack's variables.
resource "aws_ssm_parameter" "vpc_id" {
  name  = "/${local.prefix}/app/vpc_id"
  type  = "String"
  value = data.terraform_remote_state.network.outputs.vpc_id
}

# Uses the AWS-managed key (alias/aws/ssm); no secret value is stored in plain text. The value is a
# placeholder: real secrets are not managed in Terraform state.
resource "aws_ssm_parameter" "api_token" {
  name  = "/${local.prefix}/app/api_token"
  type  = "SecureString"
  value = "placeholder-rotate-out-of-band"

  lifecycle {
    ignore_changes = [value]
  }
}

data "aws_iam_policy_document" "task_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "task" {
  name                 = "${local.prefix}-app-task"
  assume_role_policy   = data.aws_iam_policy_document.task_trust.json
  permissions_boundary = var.permissions_boundary_arn
}

data "aws_iam_policy_document" "task_access" {
  statement {
    sid       = "ReadOwnParameters"
    actions   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"]
    resources = ["arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/${local.prefix}/app/*"]
  }

  statement {
    sid       = "ListArtifacts"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.artifacts.arn]
  }

  statement {
    sid       = "ReadArtifacts"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.artifacts.arn}/*"]
  }
}

resource "aws_iam_role_policy" "task" {
  name   = "app-access"
  role   = aws_iam_role.task.id
  policy = data.aws_iam_policy_document.task_access.json
}

# TEST HOOK (var.demo_slow_apply, default false): holds the state lock for 20 s so
# tests/42_app_stack.sh can attempt a second concurrent apply. Absent from every normal apply.
resource "terraform_data" "slow_apply" {
  count = var.demo_slow_apply ? 1 : 0

  provisioner "local-exec" {
    command = "sleep 20"
  }
}
