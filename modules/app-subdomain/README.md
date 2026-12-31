# app-subdomain

Publishes an existing Lambda Function URL at a real hostname: an ACM
certificate, a CloudFront distribution in front of the function, and the
Route 53 alias records that point one at the other.

Pairs with [`lambda-web-app`](../lambda-web-app), which creates the function and
the URL. This module does not know how the app is built and that module does not
know it has a hostname — a root config wires the two together, the same way it
already wires `lambda-web-app` to `dynamodb-single-table`.

## Usage

```hcl
# CloudFront accepts a viewer certificate only from us-east-1. A project that
# already deploys there can drop this block and the `providers` line below.
provider "aws" {
  alias  = "us_east_1"
  region = "us-east-1"
}

module "app" {
  source = "git::https://github.com/NateDogg12501/terraform-modules.git//modules/lambda-web-app?ref=v5.0.0"
  # ...
}

module "domain" {
  source    = "git::https://github.com/NateDogg12501/terraform-modules.git//modules/app-subdomain?ref=v5.0.0"
  providers = { aws = aws.us_east_1 }

  # Composed here, not in the module: this config is what knows the environment.
  hostname = var.environment == "production" ? "${local.slug}.${local.apex}" : "${local.slug}.${var.environment}.${local.apex}"

  # aws-account's `apps_hosted_zone_id` output. One zone for every project.
  hosted_zone_id = "Z0123456789ABCDEFGHIJ"

  lambda_function_url = module.app.lambda_function_url

  # Tagged onto the distribution. The deploy role may only change one that
  # carries its own project and environment.
  project     = local.slug
  environment = var.environment
}

output "url" {
  value = module.domain.url
}
```

## Cost

**Nothing, in any configuration this module can produce**, which is why it has
no `cost_acknowledged` gate — an absent gate here is a decision, not an
omission.

| Resource | Cost |
|---|---|
| ACM certificate | Free, always. Public certificates for use with CloudFront are not billed. |
| CloudFront | Inside the always-free tier: 1 TB out and 10 M requests a month, permanently, not for twelve months. |
| Route 53 alias records | Free to hold, and alias queries answered for a CloudFront target are free at any volume. |
| Lambda → CloudFront | $0/GB. Origin fetches from an AWS origin are not billed. |

The two things nearby that *do* cost money are not created here: the hosted zone
is $0.50/month and belongs to `aws-account`, and a dedicated-IP custom SSL
certificate is **$600/month**, which is why `viewer_certificate` pins
`sni-only` rather than leaving it to a console default.

## Before the first apply: delegate the domain

The zone has to be authoritative on the public internet before this module can
finish. ACM's DNS validation writes a record and then waits for a public
resolver to return it — so against an undelegated zone `terraform apply` does
not fail fast, it **sits for about 45 minutes and then times out**, with a
message about validation rather than about delegation.

`aws-account`'s README has the procedure. In short: `terraform output
apps_hosted_zone_name_servers`, then set those four at the registrar.

## The ownership tags are an access control

`project` and `environment` become the distribution's `Project` and
`Environment` tags, and per-project deploy roles are allowed to change a
distribution only when both match. **Changing either value on a live
distribution locks its deploy role out of it**, and the role is not allowed to
rewrite them, so a rename needs an administrator.

## The Function URL stays public

Fronting a Lambda Function URL with CloudFront does not hide it.
`https://<id>.lambda-url.<region>.on.aws` stays resolvable and usable, bypassing
this distribution.

The AWS-native fix is Origin Access Control with `authorization_type =
"AWS_IAM"`, and **it does not work for a browser application**. CloudFront signs
the origin request with SigV4 but does not hash the body — it copies
`x-amz-content-sha256` from the *viewer* request into the signature, because it
streams the body through rather than buffering it at the edge. Lambda Function
URLs reject unsigned payloads. So every GET succeeds and every POST fails with
`InvalidSignatureException` — at runtime, on the first real form submission,
having passed every plan, apply and GET-only smoke test on the way there.
[AWS's own page][oac] flags it, and its worked example is a Python script that
signs with boto3.

Computing the hash at the edge is not available either. CloudFront Functions
[cannot read the request body][cff] at all. Lambda@Edge can, but has no free
tier, bills on every request forever, and truncates bodies past its limit into a
hash that no longer matches.

So the origin is public and the application's own authentication is the security
boundary — which it already was, since a direct request to the Function URL
invokes the function either way and is refused by the same middleware. What is
genuinely lost is that nobody has to come through CloudFront, so any *edge*
control is bypassable. There are none today. Adding one worth bypassing is the
point to revisit this, and the answers then cost money: a flat-rate CloudFront
plan (which bundles WAF, and would also make the hosted zone free), or an ALB or
VPC origin at roughly $16/month. Nothing cheaper closes it. See
[`docs/decisions.md`](../../docs/decisions.md).

[oac]: https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-restricting-access-to-lambda.html
[cff]: https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/cloudfront-function-restrictions.html

## Gotchas worth knowing before you rely on it

**The provider must be us-east-1, and nothing at `init` will tell you.** This
module deliberately declares no `configuration_aliases` — that would make it
unvalidatable on its own, and this repo's CI validates every module directory as
a root config. The cost is that a missing `providers` mapping is not caught at
init, so `main.tf` carries a `precondition` that fails the **plan** naming the
region it actually found. See the comments in `versions.tf`.

**Nothing is cached.** The default cache behaviour uses
`Managed-CachingDisabled`, on purpose: this fronts an application whose every
response is per-session, and a shared cache in front of that serves one
household's data to the next visitor. The free tier's 1 TB is about transfer,
not cache hits, so caching buys nothing here worth that risk. A project with
genuinely cacheable routes should add a second cache behaviour for those paths
rather than loosening this one.

**The Host header is not forwarded, and must not be.** A Function URL routes on
its own host name, so forwarding the viewer's `Host` gets a 403 from Lambda
before the function is invoked. `Managed-AllViewerExceptHostHeader` forwards
everything else; the original host arrives as `X-Forwarded-Host`, which is what
`lambda-web-app`'s `TRUST_PROXY` is set for.

**All methods are allowed.** `allowed_methods` covers POST/PUT/PATCH/DELETE, not
the GET/HEAD that people leave at the default and then lose an afternoon to when
a form returns 405.

**Changing `hostname` replaces the certificate.** `create_before_destroy` is set
so that does not deadlock against the distribution still referencing the old
one, but it is a distribution update and takes the usual few minutes to
propagate.

**Distribution changes are slow.** Any edit redeploys to every edge location —
minutes, not seconds. That is CloudFront, not this module, but it makes an
apply here feel hung when it is merely working.
