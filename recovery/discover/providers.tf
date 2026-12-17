locals {
  # A non-null aws_endpoint means "talk to the Floci emulator instead of AWS".
  is_local = var.aws_endpoint != null
}

# Read-only: every block in this module is a data source.
provider "aws" {
  region = var.region

  skip_credentials_validation = local.is_local
  skip_requesting_account_id  = local.is_local
  skip_metadata_api_check     = local.is_local
  s3_use_path_style           = local.is_local

  dynamic "endpoints" {
    for_each = local.is_local ? [var.aws_endpoint] : []
    content {
      ec2                      = endpoints.value
      iam                      = endpoints.value
      resourcegroupstaggingapi = endpoints.value
      s3                       = endpoints.value
      ssm                      = endpoints.value
      sts                      = endpoints.value
    }
  }
}
