# generate-config example

Adopt an existing, unmanaged SSM parameter without writing its resource block by hand.

```sh
make generate-config        # from the repository root; needs `make up`
make generate-config-clean  # delete the parameter, local state and generated.tf
```

`imports.tf` holds only an `import` block. `terraform plan -generate-config-out=generated.tf` writes the
`resource "aws_ssm_parameter" "legacy"` block, `apply` imports it, and the next plan reports no changes.
State is local and gitignored: this is a walkthrough, not a stack.
