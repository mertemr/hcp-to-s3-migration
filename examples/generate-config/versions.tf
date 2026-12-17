terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # No backend block: this example keeps its state in a local terraform.tfstate (gitignored).
  # Reason: it is a throwaway walkthrough of `plan -generate-config-out` on one SSM parameter, not a
  # stack. Adopting a real resource this way would use the same backend as the rest of the root module.
}
