resource "aws_wafv2_web_acl" "this" {
  provider = aws.us_east_1

  name  = var.name
  scope = "CLOUDFRONT"

  default_action {
    allow {}
  }

  # --- Tier 1: soft gate — silent JS challenge filters bots without
  # affecting real browsers. Evaluated first so automated traffic is
  # caught before the more expensive managed rule groups run.
  rule {
    name     = "rate-challenge"
    priority = 1

    action {
      challenge {}
    }

    statement {
      rate_based_statement {
        limit                 = var.challenge_limit
        aggregate_key_type    = "IP"
        evaluation_window_sec = 60
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${var.name}-rate-challenge"
      sampled_requests_enabled   = true
    }
  }

  # --- Tier 2: hard stop — anything still hitting this threshold after
  # passing the JS challenge gets a 429. The custom response makes the
  # block distinguishable from a WAF rule-group 403 in client logs.
  rule {
    name     = "rate-block"
    priority = 2

    action {
      block {
        custom_response {
          response_code = 429
          response_header {
            name  = "Retry-After"
            value = "60"
          }
        }
      }
    }

    statement {
      rate_based_statement {
        limit                 = var.block_limit
        aggregate_key_type    = "IP"
        evaluation_window_sec = 60
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${var.name}-rate-block"
      sampled_requests_enabled   = true
    }
  }

  # --- AWS Managed Rule Groups ---

  rule {
    name     = "aws-common-rule-set"
    priority = 3

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesCommonRuleSet"
        vendor_name = "AWS"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${var.name}-common-rule-set"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "aws-known-bad-inputs"
    priority = 4

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesKnownBadInputsRuleSet"
        vendor_name = "AWS"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${var.name}-known-bad-inputs"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = var.name
    sampled_requests_enabled   = true
  }
}
