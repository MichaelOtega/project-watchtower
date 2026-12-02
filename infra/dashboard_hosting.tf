data "aws_caller_identity" "dashboard_current" {}

locals {
  dashboard_bucket_name = "watchtower-cspm-dashboard-${data.aws_caller_identity.dashboard_current.account_id}"
  github_oidc_arn       = "arn:aws:iam::${data.aws_caller_identity.dashboard_current.account_id}:oidc-provider/token.actions.githubusercontent.com"
}

# 1. Private S3 Bucket for Static Dashboard Assets
resource "aws_s3_bucket" "dashboard" {
  bucket = local.dashboard_bucket_name
}

resource "aws_s3_bucket_public_access_block" "dashboard" {
  bucket                  = aws_s3_bucket.dashboard.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "dashboard" {
  bucket = aws_s3_bucket.dashboard.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_versioning" "dashboard" {
  bucket = aws_s3_bucket.dashboard.id
  versioning_configuration {
    status = "Enabled"
  }
}

# 2. CloudFront Origin Access Control (SigV4)
resource "aws_cloudfront_origin_access_control" "dashboard" {
  name                              = "watchtower-cspm-dashboard-oac"
  description                       = "OAC for private Watchtower CSPM S3 origin"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

# 3. CloudFront Distribution (HTTPS Enforced)
resource "aws_cloudfront_distribution" "dashboard" {
  enabled             = true
  is_ipv6_enabled     = true
  default_root_object = "index.html"
  price_class         = "PriceClass_100"
  comment             = "Watchtower CSPM ISO/IEC 27001:2022 Portal"
  aliases             = ["watchtower.michaelloya.me"]

  origin {
    domain_name              = aws_s3_bucket.dashboard.bucket_regional_domain_name
    origin_id                = "s3-watchtower-dashboard"
    origin_access_control_id = aws_cloudfront_origin_access_control.dashboard.id
  }

  default_cache_behavior {
    target_origin_id       = "s3-watchtower-dashboard"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]
    compress               = true
    # AWS Managed-CachingOptimized Policy ID
    cache_policy_id        = "658327ea-f89d-4fab-a63d-7e88639e58f6"
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    acm_certificate_arn      = aws_acm_certificate.dashboard.arn
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }
}

# 4. S3 Bucket Policy (CloudFront OAC Only + Enforce TLS)
data "aws_iam_policy_document" "dashboard_bucket_policy" {
  statement {
    sid       = "AllowCloudFrontOACRead"
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.dashboard.arn}/*"]

    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.dashboard.arn]
    }
  }

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.dashboard.arn, "${aws_s3_bucket.dashboard.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "dashboard" {
  bucket = aws_s3_bucket.dashboard.id
  policy = data.aws_iam_policy_document.dashboard_bucket_policy.json
}

# 5. Least-Privilege OIDC Deployer Role (Main Branch Only)
data "aws_iam_policy_document" "dashboard_deployer_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:MichaelOtega@113137124/project-watchtower@1468635258:ref:refs/heads/main"]
    }
  }
}

resource "aws_iam_role" "dashboard_deployer" {
  name               = "watchtower-dashboard-deployer"
  assume_role_policy = data.aws_iam_policy_document.dashboard_deployer_trust.json
}

resource "aws_iam_role_policy" "dashboard_deployer_perms" {
  name = "watchtower-dashboard-s3-cf-deploy"
  role = aws_iam_role.dashboard_deployer.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = aws_s3_bucket.dashboard.arn
      },
      {
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.dashboard.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["cloudfront:CreateInvalidation"]
        Resource = aws_cloudfront_distribution.dashboard.arn
      }
    ]
  })
}

output "dashboard_bucket_name" {
  value = aws_s3_bucket.dashboard.id
}

output "cloudfront_distribution_id" {
  value = aws_cloudfront_distribution.dashboard.id
}

output "cloudfront_url" {
  value = "https://${aws_cloudfront_distribution.dashboard.domain_name}"
}

output "dashboard_deployer_role_arn" {
  value = aws_iam_role.dashboard_deployer.arn
}



# 1. A.8.10 — Expire old dashboard versions & abort stale multipart uploads ($0.00/mo)
resource "aws_s3_bucket_lifecycle_configuration" "dashboard" {
  bucket = aws_s3_bucket.dashboard.id

  rule {
    id     = "expire-noncurrent-dashboard-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 30
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

# 2. A.8.15 — Route dashboard S3 server access logs to existing access_logs sink ($0.00/mo)
resource "aws_s3_bucket_logging" "dashboard" {
  bucket        = aws_s3_bucket.dashboard.id
  target_bucket = aws_s3_bucket.access_logs.id
  target_prefix = "dashboard-access-logs/"
  depends_on    = [aws_s3_bucket_policy.access_logs]
}

# 3. A.8.15 & A.8.16 — CloudFront Standard Logging (v2) to S3 in W3C format (no ACLs, no Parquet fees)
resource "aws_cloudwatch_log_delivery_source" "cloudfront_dashboard" {
  name         = "watchtower-dashboard-cf-logs"
  log_type     = "ACCESS_LOGS"
  resource_arn = aws_cloudfront_distribution.dashboard.arn
}

resource "aws_cloudwatch_log_delivery_destination" "cloudfront_dashboard_s3" {
  name          = "watchtower-dashboard-cf-s3-dest"
  output_format = "w3c"

  delivery_destination_configuration {
    destination_resource_arn = "${aws_s3_bucket.access_logs.arn}/cloudfront-logs"
  }
}

resource "aws_cloudwatch_log_delivery" "cloudfront_dashboard" {
  delivery_source_name     = aws_cloudwatch_log_delivery_source.cloudfront_dashboard.name
  delivery_destination_arn = aws_cloudwatch_log_delivery_destination.cloudfront_dashboard_s3.arn

  depends_on = [aws_s3_bucket_policy.access_logs]
}
# 4. Custom Domain SSL Certificate (us-east-1 required for CloudFront — $0.00/mo)
resource "aws_acm_certificate" "dashboard" {
  domain_name       = "watchtower.michaelloya.me"
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

output "acm_dns_validation_records" {
  value = [
    for dvo in aws_acm_certificate.dashboard.domain_validation_options : {
      name  = dvo.resource_record_name
      type  = dvo.resource_record_type
      value = dvo.resource_record_value
    }
  ]
}