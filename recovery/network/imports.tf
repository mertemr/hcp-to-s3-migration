# Path B import blocks for stacks/network. scripts/path-b.sh copies this file into the stack as
# imports_recovery.tf, next to recovery.auto.tfvars.json (the IDs found by recovery/discover), and
# removes both after the imports are applied. Not a root module on its own.

variable "recovery_ids" {
  description = "Import IDs from recovery/discover (output ids)."
  type = object({
    vpc_id            = string
    subnet_ids        = map(string) # AZ suffix -> subnet ID, the keys of aws_subnet.private
    security_group_id = string
    egress_rule_id    = string
  })
}

import {
  to = aws_vpc.main
  id = var.recovery_ids.vpc_id
}

# for_each import: one block imports every subnet, at aws_subnet.private["a"], ["b"], ...
import {
  for_each = var.recovery_ids.subnet_ids
  to       = aws_subnet.private[each.key]
  id       = each.value
}

import {
  to = aws_security_group.internal
  id = var.recovery_ids.security_group_id
}

import {
  to = aws_vpc_security_group_egress_rule.vpc_only
  id = var.recovery_ids.egress_rule_id
}
