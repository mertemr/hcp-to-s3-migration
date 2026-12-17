# The only configuration in this example: an import block for a parameter that exists but is not
# managed. There is deliberately no `resource "aws_ssm_parameter" "legacy"` block; Terraform writes it:
#
#   terraform plan -generate-config-out=generated.tf
#
# Keep (and, if needed, edit) generated.tf, then `terraform apply` imports the parameter.
import {
  to = aws_ssm_parameter.legacy
  id = "/hcps3-example/legacy/setting"
}
