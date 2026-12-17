terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Partial configuration: `make bootstrap` passes envs/<env>/bootstrap.s3.tfbackend. The very first
  # apply runs against a temporary local backend, then migrates into the bucket it created.
  backend "s3" {}
}
