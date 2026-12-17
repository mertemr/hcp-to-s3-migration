# The import IDs for recovery/<stack>/imports.tf, as one object. scripts/path-b.sh writes it to
# stacks/<stack>/recovery.auto.tfvars.json as the variable recovery_ids.
output "ids" {
  description = "Import IDs of the stack's resources."
  # The two stacks have objects of different shapes, hence the JSON round trip.
  value = jsondecode(var.stack == "network" ? jsonencode({
    vpc_id            = one(data.aws_vpc.main[*].id)
    subnet_ids        = local.subnet_ids
    security_group_id = one(data.aws_security_group.internal[*].id)
    egress_rule_id    = one(local.egress_rule_ids)
    }) : jsonencode({
    bucket              = one(local.buckets)
    config_parameters   = local.config_parameters
    vpc_id_parameter    = lookup(local.parameters, "vpc_id", null)
    api_token_parameter = lookup(local.parameters, "api_token", null)
    role_name           = one(data.aws_iam_role.task[*].name)
    role_policy_id      = "${one(data.aws_iam_role.task[*].name)}:app-access"
  }))

  precondition {
    condition = var.stack == "network" ? (length(local.subnet_ids) > 0 && length(local.egress_rule_ids) == 1) : (
      length(local.buckets) == 1 && length(local.config_parameters) > 0 && alltrue([for k in ["vpc_id", "api_token"] : contains(keys(local.parameters), k)])
    )
    error_message = "Discovery for ${var.stack}/${var.env} is incomplete or ambiguous: expected subnets and exactly one tagged egress rule (network), or exactly one tagged bucket and the vpc_id, api_token and config parameters (app)."
  }
}
