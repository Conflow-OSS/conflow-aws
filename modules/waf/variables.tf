variable "name" {
  type = string
}

variable "challenge_limit" {
  description = "Requests from a single IP per 60s window before a silent JS challenge is issued. Real browsers solve it invisibly; bots fail."
  type        = number
  default     = 200
}

variable "block_limit" {
  description = "Requests from a single IP per 60s window before the IP is blocked with a 429. Only reachable after passing the challenge tier."
  type        = number
  default     = 400
}

variable "xss_body_excluded_paths" {
  description = "URI path prefixes excluded from CrossSiteScripting_BODY blocking. Requests to these paths that trigger the XSS body rule are counted (logged) instead of blocked. Use for file upload endpoints where binary content causes false positives."
  type        = list(string)
  default     = []
}
