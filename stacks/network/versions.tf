terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Partial configuration. Bucket, region and lock settings come from envs/<target>/<env>.s3.tfbackend;
  # the key (network/<env>/terraform.tfstate) is passed separately by scripts/tf.sh.
  backend "s3" {}
}
