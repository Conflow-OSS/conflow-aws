variable "name" {
  type = string
}

variable "alarms" {
  description = "One entry per CloudWatch alarm, all routed to the same SNS topic / Slack channel / email. alarm_description is included in the notification body, so make it actionable (what fired, what to do about it)."
  type = list(object({
    name                = string
    alarm_description   = optional(string)
    namespace           = string
    metric_name         = string
    dimensions          = optional(map(string), {})
    threshold           = number
    comparison_operator = string
    statistic           = optional(string, "Average")
    evaluation_periods  = optional(number, 3)
    period              = optional(number, 60)
  }))
}

variable "alert_email" {
  description = "Email address to receive alarm notifications. The subscription requires manual confirmation (AWS sends a confirmation email on the first apply). null disables email notifications."
  type        = string
  default     = null
}

variable "slack_channel_id" {
  type = string
}

variable "slack_team_id" {
  description = "Slack workspace ID authorized with AWS Chatbot."
  type        = string
}
