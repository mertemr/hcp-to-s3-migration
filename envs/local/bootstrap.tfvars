environment                = "local"
region                     = "eu-central-1"
bucket_name                = "hcps3-tfstate-local"
aws_endpoint               = "http://127.0.0.1:4576"
break_glass_principal_arns = ["arn:aws:iam::000000000000:root"] # the local account root; real accounts name their break-glass people or roles
break_glass_require_mfa    = false                              # Floci STS has no MFA
