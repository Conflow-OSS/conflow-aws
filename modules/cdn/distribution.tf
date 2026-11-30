# AWS-managed cache/origin-request policies, referenced by name rather than
# hardcoding their IDs — the modern replacement for the deprecated
# forwarded_values block.
data "aws_cloudfront_cache_policy" "disabled" {
  name = "Managed-CachingDisabled"
}

data "aws_cloudfront_origin_request_policy" "all_viewer" {
  name = "Managed-AllViewer"
}

data "aws_cloudfront_cache_policy" "caching_optimized" {
  name = "Managed-CachingOptimized"
}

# 6-hour TTL for static assets (the React build served by the BFF).
# Keyed on the full URL only — headers and cookies are not part of the
# cache key, since the static bundle is the same for every viewer.
resource "aws_cloudfront_cache_policy" "static_6h" {
  name        = "${var.name}-static-6h"
  default_ttl = 21600
  max_ttl     = 86400
  min_ttl     = 0

  parameters_in_cache_key_and_forwarded_to_origin {
    cookies_config {
      cookie_behavior = "none"
    }
    headers_config {
      header_behavior = "none"
    }
    query_strings_config {
      query_string_behavior = "none"
    }
  }
}

resource "aws_cloudfront_distribution" "this" {
  enabled    = true
  aliases    = [var.domain_name]
  web_acl_id = var.web_acl_arn

  origin {
    domain_name = var.alb_dns_name
    origin_id   = "alb"

    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "http-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }

    custom_header {
      name  = var.alb_required_header.name
      value = var.alb_required_header.value
    }
  }

  origin {
    domain_name              = var.bucket_regional_domain_name
    origin_id                = "cards"
    origin_access_control_id = aws_cloudfront_origin_access_control.cards.id
  }

  # Default behavior: the BFF's static assets (React build). Cached with a
  # 6-hour TTL — the bundle is the same for every viewer, re-deploying the
  # BFF container automatically serves new files and CloudFront picks them
  # up after the TTL expires (or on a manual invalidation).
  default_cache_behavior {
    target_origin_id       = "alb"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]

    cache_policy_id = aws_cloudfront_cache_policy.static_6h.id
  }

  # /api/* — dynamic traffic proxied to the backend by the BFF. Not cached;
  # every header/cookie/query string forwarded so auth tokens, SSE streams,
  # etc. work unchanged.
  ordered_cache_behavior {
    path_pattern           = var.api_path_pattern
    target_origin_id       = "alb"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods         = ["GET", "HEAD"]

    cache_policy_id          = data.aws_cloudfront_cache_policy.disabled.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer.id
  }

  # /cards/* — immutable, content-addressed card images from the private S3
  # bucket via OAC.
  ordered_cache_behavior {
    path_pattern           = var.cards_path_pattern
    target_origin_id       = "cards"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]

    cache_policy_id = data.aws_cloudfront_cache_policy.caching_optimized.id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.strip_cards_prefix.arn
    }
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    acm_certificate_arn      = var.certificate_arn
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }
}
