terraform {
  # >= 1.5 matches the rest of this repo. Nothing here needs newer: the
  # region guard in main.tf is a lifecycle precondition, which landed in 1.2.
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

# No `configuration_aliases`, and that is a decision rather than an oversight.
#
# CloudFront accepts a viewer certificate only from us-east-1, so this module
# does need a us-east-1 provider — but declaring an alias here would make the
# module impossible to validate on its own, and this repo's CI runs
# `terraform init -backend=false` plus `terraform validate` against every
# directory under modules/ as a root config. A root module that declares
# `configuration_aliases` and has nobody to pass them fails with "Provider
# configuration not present", so the alias would have cost this module its
# only automated check.
#
# Instead the caller maps its own aliased provider onto this module's default:
#
#   module "domain" {
#     source    = ".../modules/app-subdomain?ref=vX.Y.Z"
#     providers = { aws = aws.us_east_1 }
#     ...
#   }
#
# Everything here is either global (CloudFront, Route 53) or required to be in
# us-east-1 (ACM), so running the whole module in that one region is correct
# rather than merely convenient. A project already deploying to us-east-1 can
# omit the `providers` line entirely.
#
# What is lost by not declaring the alias is Terraform noticing a missing
# mapping at init. main.tf buys that back with a precondition on the
# certificate that fails the PLAN, naming the region it found — rather than
# letting ACM issue a certificate in the wrong region and CloudFront refuse it
# at apply.
