locals {
  # A non-null aws_endpoint means "talk to the Floci emulator instead of AWS".
  is_local = var.aws_endpoint != null
}

provider "aws" {
  region = var.region

  # Emulator only: no account lookup, no credential validation, path-style S3 addressing.
  skip_credentials_validation = local.is_local
  skip_requesting_account_id  = local.is_local
  skip_metadata_api_check     = local.is_local
  s3_use_path_style           = local.is_local

  # iam and sts are not used yet; the roles added later need them, so the provider is final now.
  dynamic "endpoints" {
    for_each = local.is_local ? [var.aws_endpoint] : []
    content {
      s3  = endpoints.value
      kms = endpoints.value
      iam = endpoints.value
      sts = endpoints.value
    }
  }

  default_tags {
    tags = {
      Project     = "hcp-to-s3-migration"
      Stack       = "bootstrap"
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}
