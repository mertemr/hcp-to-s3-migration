locals {
  # A non-null aws_endpoint means "talk to the Floci emulator instead of AWS".
  is_local = var.aws_endpoint != null
}

# Locally this stack is applied as the Floci root, which is also the bucket admin. On AWS the apply
# role hcps3-apply-network is used instead (see the migration guide).
provider "aws" {
  region = var.region

  skip_credentials_validation = local.is_local
  skip_requesting_account_id  = local.is_local
  skip_metadata_api_check     = local.is_local
  s3_use_path_style           = local.is_local

  dynamic "endpoints" {
    for_each = local.is_local ? [var.aws_endpoint] : []
    content {
      ec2 = endpoints.value
      sts = endpoints.value
    }
  }

  default_tags {
    tags = {
      "migration-demo:stack" = "network"
      "migration-demo:env"   = var.environment
      "managed-by"           = "terraform"
    }
  }
}
