resource "aws_lb_listener" "this" {
  for_each = { for l in var.listeners : tostring(l.port) => l }

  load_balancer_arn = aws_lb.this.arn
  port              = each.value.port
  protocol          = each.value.protocol
  certificate_arn   = each.value.protocol == "HTTPS" ? each.value.certificate_arn : null
  ssl_policy        = each.value.protocol == "HTTPS" ? "ELBSecurityPolicy-TLS13-1-2-2021-06" : null

  default_action {
    type             = var.required_header == null ? "forward" : "fixed-response"
    target_group_arn = var.required_header == null ? aws_lb_target_group.this[each.value.default_target_group_key].arn : null

    dynamic "fixed_response" {
      for_each = var.required_header == null ? [] : [1]
      content {
        content_type = "text/plain"
        message_body = "Forbidden"
        status_code  = "403"
      }
    }
  }
}

# Only exists when required_header is set — the real forward happens here,
# gated on the header CloudFront injects; the listener's own default_action
# above is the 403 fallback for everything else (direct ALB access,
# scanners, another AWS customer's CloudFront distribution matching the
# same managed prefix list).
resource "aws_lb_listener_rule" "required_header" {
  for_each = var.required_header == null ? {} : { for l in var.listeners : tostring(l.port) => l }

  listener_arn = aws_lb_listener.this[each.key].arn
  priority     = 1

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.this[each.value.default_target_group_key].arn
  }

  condition {
    http_header {
      http_header_name = var.required_header.name
      values           = [var.required_header.value]
    }
  }
}
