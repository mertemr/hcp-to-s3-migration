terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # No backend: this root module manages nothing. It only reads data sources, and its local state
  # (outputs only) is thrown away by scripts/path-b.sh after each run.
}
