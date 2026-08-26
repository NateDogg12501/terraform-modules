output "url" {
  description = "The address to give somebody. What the project's own `lambda_function_url` output used to be for, now that it is an implementation detail rather than the way in."
  value       = "https://${var.hostname}"
}

output "hostname" {
  description = "The hostname without a scheme — for a smoke test, a health check, or anything composing its own URL."
  value       = var.hostname
}

output "distribution_id" {
  description = "CloudFront distribution id. Needed to invalidate paths (`aws cloudfront create-invalidation`) — the first 1,000 paths a month are free."
  value       = aws_cloudfront_distribution.app.id
}

output "distribution_arn" {
  description = "ARN of the distribution, for a resource policy or an IAM condition that needs to name it."
  value       = aws_cloudfront_distribution.app.arn
}

output "distribution_domain_name" {
  description = "The `d111111abcdef8.cloudfront.net` name. Useful when the custom hostname is not resolving yet and you need to tell a DNS problem from an application one."
  value       = aws_cloudfront_distribution.app.domain_name
}

output "certificate_arn" {
  description = "ARN of the validated ACM certificate, in us-east-1."
  value       = aws_acm_certificate_validation.app.certificate_arn
}
