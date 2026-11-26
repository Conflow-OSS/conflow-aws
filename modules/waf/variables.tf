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
