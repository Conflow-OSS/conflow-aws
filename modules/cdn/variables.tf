variable "name" {
  type = string
}

variable "domain_name" {
  description = "Custom domain this distribution answers to, e.g. \"staging.conflow.app\" — set as the distribution's one alias."
  type        = string
}

variable "certificate_arn" {
  description = "Validated ACM cert ARN from modules/dns, covering domain_name."
  type        = string
}

variable "alb_dns_name" {
  description = "The BFF's ALB DNS name — the default behavior's origin. HTTP-only; see IaC.md's DNS & TLS section for why that's fine."
  type        = string
}

variable "alb_required_header" {
  description = "Injected as a custom header on every request this distribution forwards to the ALB origin — must match modules/alb's required_header exactly. Proves to the ALB that a request came through THIS distribution, not just any CloudFront distribution matching the managed prefix list it also allows."
  type = object({
    name  = string
    value = string
  })
}

variable "bucket_regional_domain_name" {
  description = "The cards bucket's regional domain name — the /cards/* behavior's origin, reached via Origin Access Control."
  type        = string
}

variable "cards_path_pattern" {
  type    = string
  default = "/cards/*"
}

variable "api_path_pattern" {
  description = "Path pattern for dynamic API traffic — forwarded to the ALB uncached."
  type        = string
  default     = "/api/*"
}

variable "web_acl_arn" {
  description = "WAF web ACL ARN to associate with this distribution (must be in us-east-1). Wired from modules/waf at the infra layer."
  type        = string
}
