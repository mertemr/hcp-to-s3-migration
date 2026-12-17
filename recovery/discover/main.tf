# Looks up the IDs of one stack's resources so that recovery/<stack>/imports.tf can import them.
# Everything is found by the tags every stack sets through default_tags (migration-demo:stack and
# migration-demo:env). The two exceptions are resources that no tag-filtered data source returns: the
# IAM role (IAM is not in the tagging API; looked up by name, then its tags are checked) and its
# inline policy (no data source; its import ID is "<role>:<policy name>").
# Each lookup fails loudly when it finds no match or several, rather than guessing.

locals {
  network = var.stack == "network" ? 1 : 0
  app     = var.stack == "app" ? 1 : 0
  tags = {
    "migration-demo:stack" = var.stack
    "migration-demo:env"   = var.env
  }
  prefix = "hcps3-${var.env}"
}

# --- network --------------------------------------------------------------------------------------

data "aws_vpc" "main" {
  count = local.network
  tags  = local.tags # errors unless exactly one VPC carries both tags
}

data "aws_subnets" "private" {
  count = local.network

  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.main[0].id]
  }
  tags = local.tags
}

# One read per subnet, to key it the way stacks/network does: by AZ suffix ("a", "b").
data "aws_subnet" "private" {
  for_each = toset(local.network == 1 ? data.aws_subnets.private[0].ids : [])
  id       = each.value
}

data "aws_security_group" "internal" {
  count  = local.network
  vpc_id = data.aws_vpc.main[0].id
  tags   = local.tags
}

data "aws_vpc_security_group_rules" "internal" {
  count = local.network

  filter {
    name   = "group-id"
    values = [data.aws_security_group.internal[0].id]
  }
}

# Rule-by-rule read: the group can also hold rules Terraform does not manage (such as the default
# allow-all egress rule), which carry no migration-demo tags.
data "aws_vpc_security_group_rule" "internal" {
  for_each               = toset(local.network == 1 ? data.aws_vpc_security_group_rules.internal[0].ids : [])
  security_group_rule_id = each.value
}

locals {
  subnet_ids = { for id, s in data.aws_subnet.private : trimprefix(s.availability_zone, var.region) => id }
  egress_rule_ids = [
    for id, r in data.aws_vpc_security_group_rule.internal : id
    if r.is_egress && lookup(r.tags, "migration-demo:stack", "") == var.stack && lookup(r.tags, "migration-demo:env", "") == var.env
  ]
}

# --- app ------------------------------------------------------------------------------------------

data "aws_resourcegroupstaggingapi_resources" "app" {
  count = local.app

  dynamic "tag_filter" {
    for_each = local.tags
    content {
      key    = tag_filter.key
      values = [tag_filter.value]
    }
  }
}

locals {
  tagged_arns = local.app == 1 ? data.aws_resourcegroupstaggingapi_resources.app[0].resource_tag_mapping_list[*].resource_arn : []
  buckets     = [for a in local.tagged_arns : trimprefix(a, "arn:aws:s3:::") if startswith(a, "arn:aws:s3:::")]
}

data "aws_ssm_parameters_by_path" "app" {
  count           = local.app
  path            = "/${local.prefix}/app"
  with_decryption = false
}

locals {
  # Parameter name -> short name ("log_level"); vpc_id and api_token are separate resources in the stack.
  parameters        = local.app == 1 ? { for n in data.aws_ssm_parameters_by_path.app[0].names : trimprefix(n, "/${local.prefix}/app/") => n } : {}
  config_parameters = { for k, n in local.parameters : k => n if !contains(["vpc_id", "api_token"], k) }
}

data "aws_iam_role" "task" {
  count = local.app
  name  = "${local.prefix}-app-task"

  lifecycle {
    postcondition {
      condition     = lookup(self.tags, "migration-demo:stack", "") == var.stack && lookup(self.tags, "migration-demo:env", "") == var.env
      error_message = "IAM role ${local.prefix}-app-task does not carry the migration-demo tags of ${var.stack}/${var.env}; not importing it."
    }
  }
}
