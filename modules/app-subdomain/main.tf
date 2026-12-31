locals {
  # lambda-web-app outputs a URL; CloudFront's origin wants a bare host. Two
  # replaces rather than a regex so what is being removed is readable: the
  # scheme, then the trailing slash the Function URL always carries.
  origin_domain = replace(replace(var.lambda_function_url, "https://", ""), "/", "")

  # One origin, named once. CloudFront requires the id to match between the
  # origin block and the cache behaviour that points at it, and a typo there
  # is an apply-time error rather than anything subtle.
  origin_id = "lambda-function-url"
}

# ---------------------------------------------------------------------------
# Certificate
# ---------------------------------------------------------------------------

# Whichever region this module's provider is configured for — which has to be
# us-east-1, because CloudFront accepts a viewer certificate from nowhere else.
# versions.tf explains why that arrives as a provider mapping from the caller
# rather than an alias declared here.
data "aws_region" "current" {}

# DNS validation, not email: the zone is in this account and Terraform can
# write the validation record itself, so issuance needs no human. The catch is
# below, on aws_acm_certificate_validation.
resource "aws_acm_certificate" "app" {
  domain_name       = var.hostname
  validation_method = "DNS"

  lifecycle {
    # A certificate cannot be replaced while a distribution references it, and
    # a changed hostname replaces it. Without this the plan deadlocks: the new
    # certificate cannot be created until the old one is released, and the old
    # one cannot be released until the distribution moves to the new one.
    create_before_destroy = true

    # The guard versions.tf promises. Without it a project deploying outside
    # us-east-1 that forgets the `providers` mapping gets a certificate issued
    # perfectly happily in its own region, and finds out only when CloudFront
    # refuses to attach it — by which point there is a real certificate in the
    # wrong place to clean up. Failing the plan costs nothing and says why.
    precondition {
      condition     = data.aws_region.current.region == "us-east-1"
      error_message = "app-subdomain must run against a us-east-1 provider — CloudFront accepts viewer certificates from no other region — but this provider is configured for ${data.aws_region.current.region}. Add an aliased provider and pass it: providers = { aws = aws.us_east_1 }. See the module README."
    }
  }
}

# ACM asks for one CNAME per name on the certificate. There is one name here,
# so for_each over a single-element set — written as a loop anyway because the
# shape of domain_validation_options is what it is, and hardcoding [0] breaks
# silently the day somebody adds a subject alternative name.
resource "aws_route53_record" "cert_validation" {
  for_each = {
    for dvo in aws_acm_certificate.app.domain_validation_options : dvo.domain_name => {
      name   = dvo.resource_record_name
      record = dvo.resource_record_value
      type   = dvo.resource_record_type
    }
  }

  zone_id = var.hosted_zone_id
  name    = each.value.name
  type    = each.value.type
  records = [each.value.record]
  ttl     = 60

  # ACM reissues on renewal and can reuse an existing validation record. If one
  # is already there with the same name — a previous certificate for the same
  # hostname — take it over rather than failing the apply on a record Terraform
  # did not create.
  allow_overwrite = true
}

# Blocks until ACM has seen the record above resolve on the public internet.
#
# **This is where an undelegated zone shows up, and it does not fail fast.**
# ACM writes nothing and asks nothing of AWS here — it waits for a public
# resolver to return the CNAME. If the domain's name servers at the registrar
# do not yet point at this zone, the record exists, resolves for nobody, and
# this resource sits for about 45 minutes before timing out with a message
# about validation rather than about delegation.
#
# So: finish the delegation at the registrar before the first apply of any
# project. aws-account's README has the four name servers and the procedure.
resource "aws_acm_certificate_validation" "app" {
  certificate_arn         = aws_acm_certificate.app.arn
  validation_record_fqdns = [for r in aws_route53_record.cert_validation : r.fqdn]
}

# ---------------------------------------------------------------------------
# Distribution
# ---------------------------------------------------------------------------

# AWS-managed policies, looked up by name rather than pasted as ids. The ids
# are stable public constants, but `4135ea2d-6df8-44a3-9df3-4b5a84be39ad` in a
# config tells a reader nothing, and the lookup costs one API call at plan time.

# Cache nothing. This module fronts an application, not a bucket: every
# response is per-user and per-session, and a cache in front of it serves one
# household's ledger to the next visitor. The free tier's 1TB is about data
# transfer, not cache hits, so caching buys nothing here that is worth that
# risk. A project with genuinely cacheable routes should add a second cache
# behaviour for those paths rather than loosening this one.
data "aws_cloudfront_cache_policy" "caching_disabled" {
  name = "Managed-CachingDisabled"
}

# Forward everything EXCEPT the Host header, which is the whole reason this
# policy exists. A Lambda Function URL routes on its own host name; forwarding
# the viewer's `Host: kids-ledger.schlechte.family` to it produces a 403 from
# Lambda before the function is ever invoked. The original host survives in
# X-Forwarded-Host, which is what lambda-web-app's TRUST_PROXY setting is for.
data "aws_cloudfront_origin_request_policy" "all_viewer_except_host" {
  name = "Managed-AllViewerExceptHostHeader"
}

resource "aws_cloudfront_distribution" "app" {
  enabled         = true
  is_ipv6_enabled = true
  comment         = var.hostname
  price_class     = var.price_class

  aliases = [var.hostname]

  # Who owns this distribution. Not decoration: a distribution id is minted at
  # creation, so no IAM policy can name one in advance, and these two tags are
  # what a per-project deploy role's policy matches instead. The provider sends
  # them inside CreateDistributionWithTags, so there is no untagged moment.
  tags = {
    Project     = var.project
    Environment = var.environment
  }

  origin {
    domain_name = local.origin_domain
    origin_id   = local.origin_id

    custom_origin_config {
      http_port  = 80
      https_port = 443

      # A Function URL speaks HTTPS only. "match-viewer" would send plain HTTP
      # for a plain-HTTP viewer request and get nothing back.
      origin_protocol_policy = "https-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  default_cache_behavior {
    target_origin_id = local.origin_id

    # Every method, not just the readable ones. GET/HEAD alone is the default
    # people leave in place and then spend an afternoon on when a form returns
    # 405.
    allowed_methods = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods  = ["GET", "HEAD"]

    viewer_protocol_policy = "redirect-to-https"
    compress               = true

    cache_policy_id          = data.aws_cloudfront_cache_policy.caching_disabled.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_except_host.id
  }

  # Required by the provider, and there is nothing to restrict: these are
  # family apps behind their own login, not something with a licensing
  # geography. Geo-blocking is available here if a project ever wants it.
  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    # Taken from the VALIDATION resource, not from the certificate, and that is
    # what orders the apply correctly. The certificate's ARN exists the moment
    # ACM accepts the request; attaching it before validation finishes fails
    # with an error about an unusable certificate that says nothing about DNS.
    # Reading it from here makes the wait an explicit dependency edge.
    acm_certificate_arn = aws_acm_certificate_validation.app.certificate_arn

    # SNI, not a dedicated IP. A dedicated-IP custom SSL certificate is $600 a
    # month — the single most expensive thing anyone can accidentally turn on
    # in CloudFront, and it is one dropdown away in the console.
    ssl_support_method = "sni-only"

    # 2021, not the provider default. The older policies still permit TLS 1.0
    # and 1.1, which nothing this serves has any use for.
    minimum_protocol_version = "TLSv1.2_2021"
  }
}

# ---------------------------------------------------------------------------
# DNS
# ---------------------------------------------------------------------------

# A and AAAA, because the distribution has is_ipv6_enabled and half the point
# of an alias record is that both are free. An A record alone leaves every
# IPv6-only client resolving nothing.
#
# ALIAS, not CNAME, and the difference is money as well as correctness: alias
# queries answered for a CloudFront target are free at any volume, while CNAME
# queries bill at $0.40/million. It is also the only form that works at a zone
# apex, should a project ever want one.
resource "aws_route53_record" "app_ipv4" {
  zone_id = var.hosted_zone_id
  name    = var.hostname
  type    = "A"

  alias {
    name                   = aws_cloudfront_distribution.app.domain_name
    zone_id                = aws_cloudfront_distribution.app.hosted_zone_id
    evaluate_target_health = false
  }
}

resource "aws_route53_record" "app_ipv6" {
  zone_id = var.hosted_zone_id
  name    = var.hostname
  type    = "AAAA"

  alias {
    name                   = aws_cloudfront_distribution.app.domain_name
    zone_id                = aws_cloudfront_distribution.app.hosted_zone_id
    evaluate_target_health = false
  }
}
