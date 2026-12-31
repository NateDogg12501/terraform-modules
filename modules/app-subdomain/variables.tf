variable "hostname" {
  description = <<-EOT
    The fully-qualified hostname this app answers on, e.g.
    "kids-ledger.schlechte.family" or "kids-ledger.staging.schlechte.family".

    **Composed by the root config, not here.** This module takes a finished
    string for the same reason lambda-web-app takes a finished app_name: the
    root config is what knows the environment, and a module that assembled
    `<slug>.<env>.<apex>` itself would have to be taught every naming scheme
    anybody ever wants. It also means a project wanting a differently-shaped
    hostname needs no change to this module at all.

    Must sit inside the zone named by hosted_zone_id. That is not checked here
    — Route 53 refuses a record outside its own zone at apply time, with a
    message that says so.
  EOT
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?([.][a-z0-9]([a-z0-9-]*[a-z0-9])?)+$", var.hostname))
    error_message = "hostname must be a bare lowercase FQDN with at least one dot and no trailing dot (e.g. \"kids-ledger.schlechte.family\")."
  }
}

variable "project" {
  description = <<-EOT
    The project that owns this distribution, e.g. "kids-ledger". Stamped as the
    `Project` tag.

    Required, with no default, because a deploy role is allowed to change only
    a distribution carrying its own project and environment. An untagged one
    cannot be updated by its own project, so forgetting this has to fail the
    plan rather than a later deploy.

    Must equal the slug the deploy role was provisioned with.
  EOT
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]*$", var.project))
    error_message = "project must be the project's slug: lowercase letters, digits and hyphens (e.g. \"kids-ledger\")."
  }
}

variable "environment" {
  description = <<-EOT
    The environment this distribution serves, e.g. "staging". Stamped as the
    `Environment` tag.

    Separate from `project` rather than joined to it, so a policy can match
    one project, one environment tier, or both. Required for the same reason.
  EOT
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]*$", var.environment))
    error_message = "environment must be lowercase letters, digits and hyphens (e.g. \"staging\")."
  }
}

variable "hosted_zone_id" {
  description = <<-EOT
    The Route 53 public hosted zone this module writes into — both the
    certificate's DNS validation records and the alias records for the app.

    One zone serves every project in the account. It is created once by the
    account bootstrap (aws-account's route53.tf) and published as its
    `apps_hosted_zone_id` output. This module never creates a zone, and a
    project that creates one of its own has bought a second $0.50/month for
    nothing.
  EOT
  type        = string
}

variable "lambda_function_url" {
  description = <<-EOT
    The origin: lambda-web-app's `lambda_function_url` output, passed through
    whole. This module trims the scheme and trailing slash itself rather than
    asking for a bare hostname, so the wiring at the call site is one output
    into one input with nothing to get wrong in between.

    ## The Function URL stays public, and that is a decision

    A Lambda Function URL is public DNS. Fronting it with CloudFront does not
    hide it: `https://<id>.lambda-url.<region>.on.aws` stays resolvable and
    usable, bypassing this distribution.

    The AWS-native fix is Origin Access Control with
    `authorization_type = "AWS_IAM"`, and it does not work for a browser
    application. CloudFront signs the origin request with SigV4 but does not
    hash the body — it copies `x-amz-content-sha256` from the VIEWER request
    into the signature, because it streams the body through rather than
    buffering it at the edge. Lambda Function URLs reject unsigned payloads.
    So every GET succeeds and every POST fails with InvalidSignatureException,
    at runtime, on the first real form submission:

      https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-restricting-access-to-lambda.html

    Computing that hash at the edge is not available either: CloudFront
    Functions cannot read the request body at all, and Lambda@Edge — which
    can — has no free tier, bills on every request forever, and truncates
    bodies past 1 MB into a hash that no longer matches.

    So the origin is public, and the application's own authentication is the
    security boundary — which it already was, since a direct request to the
    Function URL invokes the function either way and gets refused by the same
    middleware. See this repo's docs/decisions.md for the full reasoning and
    for what would change it: edge controls worth bypassing (a WAF rule, rate
    limiting) make an ALB or VPC origin worth its ~$16/month, and nothing
    cheaper closes this.
  EOT
  type        = string

  validation {
    condition     = can(regex("^https://[a-z0-9]+[.]lambda-url[.][a-z0-9-]+[.]on[.]aws/?$", var.lambda_function_url))
    error_message = "lambda_function_url must be a Lambda Function URL as lambda-web-app outputs it (https://<id>.lambda-url.<region>.on.aws/). A CloudFront domain, an API Gateway URL or a bare hostname will not do."
  }
}

variable "price_class" {
  description = <<-EOT
    Which edge locations serve this distribution.

    PriceClass_100 (North America and Europe) rather than PriceClass_All.
    Inside the always-free 1TB the choice costs nothing either way, so this is
    about what happens PAST it: the cheaper classes carry lower per-GB rates,
    and a distribution serving a household has no use for South American and
    Asia-Pacific edges it would pay more for.

    Raise it deliberately for an audience that is actually there. It is an
    in-place update — the distribution redeploys, it is not replaced.
  EOT
  type        = string
  default     = "PriceClass_100"

  validation {
    condition     = contains(["PriceClass_100", "PriceClass_200", "PriceClass_All"], var.price_class)
    error_message = "price_class must be one of PriceClass_100, PriceClass_200, PriceClass_All."
  }
}
