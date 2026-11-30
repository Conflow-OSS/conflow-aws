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

        rule_action_override {
          name = "SizeRestrictions_BODY"
          action_to_use {
            count {}
          }
        }

        dynamic "rule_action_override" {
          for_each = length(var.xss_body_excluded_paths) > 0 ? [1] : []
          content {
            name = "CrossSiteScripting_BODY"
            action_to_use {
              count {}
            }
          }
        }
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

  # --- XSS body re-block: restores CrossSiteScripting_BODY protection on
  # all paths except the excluded upload endpoints.
  dynamic "rule" {
    for_each = length(var.xss_body_excluded_paths) > 0 ? [1] : []
    content {
      name     = "xss-body-reblock"
      priority = 5

      action {
        block {}
      }

      statement {
        and_statement {
          statement {
            label_match_statement {
              scope = "LABEL"
              key   = "awswaf:managed:aws:core-rule-set:CrossSiteScripting_Body"
            }
          }
          statement {
            not_statement {
              statement {
                regex_pattern_set_reference_statement {
                  arn = aws_wafv2_regex_pattern_set.xss_excluded_paths[0].arn
                  field_to_match {
                    uri_path {}
                  }
                  text_transformation {
                    priority = 0
                    type     = "NONE"
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${var.name}-xss-body-reblock"
        sampled_requests_enabled   = true
      }
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = var.name
    sampled_requests_enabled   = true
  }
}

resource "aws_wafv2_regex_pattern_set" "xss_excluded_paths" {
  count    = length(var.xss_body_excluded_paths) > 0 ? 1 : 0
  provider = aws.us_east_1

  name  = "${var.name}-xss-excluded-paths"
  scope = "CLOUDFRONT"

  dynamic "regular_expression" {
    for_each = var.xss_body_excluded_paths
    content {
      regex_string = "^${regular_expression.value}"
    }
  }
}
