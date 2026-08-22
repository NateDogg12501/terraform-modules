# lambda-web-app

Deploys a Node app (via [Lambda Web Adapter](https://github.com/awslabs/aws-lambda-web-adapter))
behind a public Lambda Function URL, staying inside AWS's Always Free tier:
Lambda's 1M free requests/month, no ALB, no API Gateway.

Gotchas worth knowing before you rely on it: public Function URLs need
**two** separate `aws_lambda_permission` statements (not one — see the
comments in `main.tf`), and this requires the AWS provider v6+.

`source_dir` must contain a `run.sh` (with a shebang, e.g. `#!/bin/sh\nexec
node server.js`) — the Lambda Web Adapter's zip-package handler execs it
directly. The module zips `source_dir` itself via `scripts/zip_lambda.py`
(needs `python3` on PATH at apply time) rather than the more common
`archive_file` data source, because `archive_file` mirrors whatever
executable bit it reads from the host filesystem — and on Windows there is
no such bit for it to read, so a zip built by `terraform apply` on Windows
silently drops `run.sh`'s +x, and the Lambda then fails to start. Confirmed
by an actual `archive_file` zip built on Windows: exec bit lost 100% of the
time. This module's zip script sets the mode explicitly instead, so it's
correct regardless of host OS.

Two resource preconditions reject an unbuilt `source_dir` at plan time. They
exist because `fileset()` returns an *empty set* for a directory that doesn't
exist rather than erroring — so without them, forgetting the build step
produced a valid but empty zip and an apply that reported success while
deploying a Lambda with no code in it. Swapping `archive_file` (which failed
loudly with `could not archive missing directory`) for the zip script quietly
removed that safety net; the preconditions put it back.

Deliberately does **not** manage a datastore or its IAM permissions — pair
with `dynamodb-single-table` (or nothing, if your app is stateless) and
attach any extra policies to `lambda_role_name` from your root config.

## Logs

The module declares the `/aws/lambda/<app_name>` log group itself, with
`retention_in_days` (default 14, `0` for never expire). Left to Lambda, that
group gets auto-created with retention **Never Expire** and — because it isn't
in Terraform state — survives `terraform destroy` and keeps accruing storage
against CloudWatch Logs' 5GB free tier forever.

**Upgrading a deployment that already exists on v1.x:** the auto-created group
is already there, so the first apply fails with
`ResourceAlreadyExistsException`. Import it once, then apply:

```bash
terraform import 'module.app.aws_cloudwatch_log_group.lambda' '/aws/lambda/my-app'
```

Substitute your own module block name for `app` and your `app_name` for
`my-app`. A deployment that has never been applied needs nothing. See
[`CHANGELOG.md`](../../CHANGELOG.md) for the full note — including that the
post-import plan will show retention changing away from Never Expire, which
ages out logs older than whatever you set.

## Usage

```hcl
module "app" {
  source = "git::https://github.com/NateDogg12501/terraform-modules.git//modules/lambda-web-app?ref=v4.0.0"

  app_name   = "my-app"
  aws_region = var.aws_region
  source_dir = "${path.module}/../dist-lambda"

  # Required. The ceiling on the execution role — pass aws-account's
  # `application_boundary_arn` output. See below.
  permissions_boundary_arn = var.application_boundary_arn

  ssm_secret_env_vars = {
    APP_PASSWORD   = "/my-app/app_password"
    SESSION_SECRET = "/my-app/session_secret"
  }

  environment_variables = {
    WEB_DIST = "/var/task/web"
  }
}

# Grant the Lambda whatever it actually needs to talk to — this module
# intentionally never assumes what that is.
resource "aws_iam_role_policy" "app_datastore_access" {
  name = "${var.app_name}-datastore-access"
  role = module.app.lambda_role_name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["dynamodb:GetItem", "dynamodb:PutItem"]
      Resource = [module.table.table_arn]
    }]
  })
}

output "url" {
  value = module.app.lambda_function_url
}
```

## Before `terraform apply`

1. Build your Lambda artifact into `source_dir` (this module zips it, it does not build it).
2. Create every SSM parameter named in `ssm_secret_env_vars`:
   ```bash
   aws ssm put-parameter --name "/my-app/app_password" --type SecureString --value "..."
   ```

## `permissions_boundary_arn` is required

No default, deliberately, and the same reasoning as
`github-oidc-deploy-role` — one convention for one idea, in one repo.

A permissions boundary caps the execution role's effective permissions to the
intersection of the boundary and whatever is attached to it. That still holds
if a root config over-grants in the `aws_iam_role_policy` it attaches to
`lambda_role_name`, and it still holds if something attaches an extra policy
out of band later.

This is the execution role — the principal Lambda runs your request handler as.
It is the only role in the account reachable from the public internet without
first compromising CI, and until v4.0.0 it was the only role class in the
account with no ceiling on it at all.

**Why required and not optional-with-a-default.** Optional would have made this
a MINOR release that every project could adopt by bumping a tag, and every
project that never set the argument would have stayed exactly as exposed as
before, with nothing anywhere saying so. That is the failure mode that is
invisible. Required fails the plan once, names the missing argument, and is
fixed by one line. Pass aws-account's `application_boundary_arn` output:

```hcl
permissions_boundary_arn = var.application_boundary_arn
```

**The ARN is not yours to choose.** aws-account conditions the deploy role's
`iam:CreateRole` on `iam:PermissionsBoundary` naming that exact policy. A
syntactically valid but different policy ARN passes this module's validation
and is then refused by AWS at apply time with `AccessDenied`, because the
condition is evaluated by IAM, not here.

## `iam_path` defaults to `/`, and changing it replaces the role

`path` is immutable on an IAM role. The AWS provider marks it `ForceNew`, so
changing it is a destroy-and-recreate rather than an update. Measured rather
than assumed — a plan whose only changed attribute was `path`:

```
~ path = "/" -> "/application/" # forces replacement
Plan: 1 to add, 0 to change, 1 to destroy.
```

For a deployed function that means the execution role Lambda is configured with
is destroyed and recreated, and anything attached to it from outside this
module goes with it — including the `aws_iam_role_policy` the usage example
above attaches for DynamoDB.

Contrast with the boundary, which is why the two arguments landed together but
behave nothing alike:

| Change | Mechanism | Effect on a live function |
|---|---|---|
| add `permissions_boundary_arn` | `PutRolePermissionsBoundary` | in-place, role untouched otherwise |
| change `iam_path` | `DeleteRole` + `CreateRole` | role replaced, out-of-module policies destroyed |

So the default is `/`, which is where every role this module has ever created
already lives. Adopting v4.0.0 on an existing project is a boundary-only
change: in place, no replacement, nothing to import.

Set `iam_path` for a **new** project if you want application roles grouped
under one path, or set it on an existing one deliberately, in an apply you are
watching. Changing this module's *default* in a future release would be a MAJOR
release by itself, because it would replace the execution role of every
consumer that never set it on a tag bump they expected to be routine.

## `ssm_secret_env_vars` is resolved at apply time, not at runtime

This module reads each parameter with a `data` source and writes the decrypted
value into the function's `environment`. **There is no runtime lookup.** The
consequence is worth stating before it costs you an afternoon:

> Changing an SSM parameter changes nothing that is already deployed. The
> function keeps serving the value it was applied with until the next
> `terraform apply`.

So rotating a secret is two steps — set it, then redeploy every environment
that consumes it — and nothing fails or warns in between. The symptom of
forgetting the second step is the confusing one: a credential that is correct
in SSM and rejected by the running app, or correct in one environment and
rejected in another.

**How to tell whether a deployed function is current.** Compare the function's
environment against SSM without printing either:

```bash
aws lambda get-function-configuration --function-name my-app --query 'Environment.Variables.APP_PASSWORD' --output text > /tmp/a
aws ssm get-parameter --name /my-app/app_password --with-decryption --query 'Parameter.Value' --output text > /tmp/b
cmp -s /tmp/a /tmp/b && echo current || echo STALE; rm -f /tmp/a /tmp/b
```

If you run more than a couple of projects, do this properly instead — a version
comparison across the whole account, with no values on disk at all:
[`aws-account/scripts/credential-doctor.js`](https://github.com/NateDogg12501/aws-account/blob/main/scripts/credential-doctor.js).

**Why it works this way, and why that is not obviously wrong.** Reading SSM at
runtime instead would make rotation take effect without a redeploy, at the cost
of an SSM call on the cold path, an `ssm:GetParameter` grant on the execution
role (this module attaches `AWSLambdaBasicExecutionRole` and nothing else), and
a startup failure mode when SSM is unreachable that currently cannot happen.
Apply-time resolution is the deliberate trade: a deployed function has no
runtime dependency on SSM at all. Rotation is the price, and it is a documented
price rather than a hidden one.
