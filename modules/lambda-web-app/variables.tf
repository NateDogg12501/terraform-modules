variable "app_name" {
  description = "Name used for the Lambda function and its IAM role"
  type        = string
}

variable "source_dir" {
  description = "Directory containing the already-built Lambda artifact (e.g. \"../dist-lambda\"). This module zips it — it does not build it. Run your build step before `terraform apply`."
  type        = string
}

variable "runtime" {
  description = "Lambda runtime"
  type        = string
  default     = "nodejs22.x"
}

variable "lambda_architecture" {
  description = "Lambda instruction set architecture (\"x86_64\" or \"arm64\")"
  type        = string
  default     = "x86_64"

  validation {
    condition     = contains(["x86_64", "arm64"], var.lambda_architecture)
    error_message = "lambda_architecture must be \"x86_64\" or \"arm64\"."
  }
}

variable "lambda_web_adapter_layer_arn" {
  description = <<-EOT
    Lambda Web Adapter layer ARN. Leave unset to use a computed default
    (region + architecture, pinned to a specific adapter version) — check
    https://github.com/awslabs/aws-lambda-web-adapter/releases for the
    current version before relying on the default.
  EOT
  type        = string
  default     = null
}

variable "aws_region" {
  description = "Region this Lambda deploys into — only used to compute the default adapter layer ARN above, does not configure the provider (that's the root config's job)"
  type        = string
}

variable "memory_size" {
  description = "Lambda memory in MB"
  type        = number
  default     = 256
}

variable "timeout" {
  description = "Lambda timeout in seconds"
  type        = number
  default     = 10
}

variable "port" {
  description = "Port your app listens on inside the Lambda Web Adapter runtime"
  type        = string
  default     = "8080"
}

variable "health_check_path" {
  description = "Path the Lambda Web Adapter polls to consider the app ready"
  type        = string
  default     = "/api/health"
}

variable "retention_in_days" {
  description = <<-EOT
    Retention for this function's CloudWatch log group. Defaults to 14 days,
    not "forever": CloudWatch Logs' free tier is 5GB of ingestion/storage per
    month, and unbounded retention turns that into a bill that only ever grows.
    Set 0 for Never Expire if you genuinely need it — that is a cost decision,
    so log it in your project's docs/decisions.md.
  EOT
  type        = number
  default     = 14

  validation {
    # CloudWatch accepts only this fixed set — an arbitrary number (say 10)
    # is rejected by the API at apply time, well after the plan looked fine.
    condition = contains(
      [0, 1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653],
      var.retention_in_days
    )
    error_message = "retention_in_days must be one of CloudWatch's accepted values: 0 (never expire), 1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653."
  }
}

variable "environment_variables" {
  description = "Plain (non-secret) environment variables to set on the function"
  type        = map(string)
  default     = {}
}

variable "ssm_secret_env_vars" {
  description = <<-EOT
    Map of env-var-name => SSM SecureString parameter path. Each parameter's
    decrypted value is injected as that environment variable. Terraform only
    reads these — it never creates or owns their value. Create each one
    yourself first:
      aws ssm put-parameter --name "<path>" --type SecureString --value "..."

    Resolved at APPLY time and baked into the function's environment — there is
    no runtime lookup. Changing a parameter afterwards changes nothing that is
    already deployed, silently, until the next apply. Rotating a secret is
    therefore two steps: set it, then redeploy every environment that consumes
    it. See this module's README.
  EOT
  type        = map(string)
  default     = {}
}

variable "permissions_boundary_arn" {
  description = <<-EOT
    ARN of the permissions boundary policy attached to the function's execution
    role. **Required, on purpose — there is no default.**

    A boundary caps what the execution role can ever do, whatever is attached
    to it later and by whom. This is the role Lambda runs your request handler
    as, so it is the one principal in the account an attacker can reach without
    first compromising CI — and until this argument existed it was the only
    role class in the account with no ceiling at all.

    Required rather than optional for the same reason github-oidc-deploy-role
    makes it required, and the reasoning transfers exactly: these roles are
    created by automation from a template, so an optional argument means one
    forgotten line produces an unbounded role that nothing complains about.
    Optional would have made this a MINOR release that silently left every
    project that never set it exactly as exposed as before. Required makes the
    plan fail instead, once, with a message naming the argument.

    This module consumes the boundary; it does not create it. That policy is
    account-scoped and belongs in the account bootstrap config — pass
    aws-account's `application_boundary_arn` output.

    Whoever creates this role may also be required BY THAT BOUNDARY'S OWNER to
    stamp this exact ARN: aws-account conditions the deploy role's
    iam:CreateRole on `iam:PermissionsBoundary` naming it. Passing a different
    valid policy ARN is refused by AWS at apply time, not here.
  EOT
  type        = string

  validation {
    condition     = can(regex("^arn:aws[a-z-]*:iam::(aws|[0-9]{12}):policy/", var.permissions_boundary_arn))
    error_message = "permissions_boundary_arn must be an IAM policy ARN (arn:aws:iam::<account-id>:policy/... or an AWS-managed arn:aws:iam::aws:policy/...). A role ARN or an empty string will not do."
  }
}

variable "iam_path" {
  description = <<-EOT
    IAM path for the execution role. Grouping application roles under one path
    makes them selectable as a set — e.g. a boundary or SCP that constrains
    arn:aws:iam::*:role/application/*.

    **The default is "/" and changing it is not free.** `path` is immutable on
    an IAM role: the AWS provider marks it ForceNew, so moving an existing role
    to a new path is a destroy-and-recreate, not an update. Measured, not
    assumed — `terraform plan` on a role whose only changed attribute was
    `path` reports:

        ~ path = "/" -> "/application/" # forces replacement
        Plan: 1 to add, 0 to change, 1 to destroy.

    For a deployed function that means the execution role Lambda is configured
    with is deleted and recreated, and anything attached to it out-of-module —
    notably the `aws_iam_role_policy` a root config attaches for DynamoDB — is
    destroyed with it and must be recreated in the same apply.

    So the default stays "/", which is where every role this module has ever
    created already lives. That keeps `permissions_boundary_arn` a pure
    in-place update: adding a boundary to an existing role is
    PutRolePermissionsBoundary, which changes nothing else about it.

    Set this only for a NEW project, or deliberately, with the replacement
    understood. Changing this module's DEFAULT later would be a MAJOR release
    on its own — it would replace the execution role of every consumer that
    never set it, on a tag bump they expected to be routine.
  EOT
  type        = string
  default     = "/"

  validation {
    condition     = can(regex("^/([A-Za-z0-9+=,.@_-]+/)*$", var.iam_path))
    error_message = "iam_path must begin and end with \"/\" (\"/\" itself is valid)."
  }
}
