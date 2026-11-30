variable "name" {
  description = "Configuration name, e.g. \"conflow-staging-alerts\". Also used as the IAM role name prefix."
  type        = string
}

variable "slack_channel_id" {
  description = "Slack channel ID (e.g. C0CMFGM7D3P). AWS allows one chatbot configuration per channel per account."
  type        = string
}

variable "slack_team_id" {
  description = "Slack workspace ID authorized with AWS Chatbot (Amazon Q Developer in chat applications)."
  type        = string
}

variable "sns_topic_arns" {
  description = "SNS topic ARNs this channel subscribes to. One config can receive from multiple topics (e.g. all alerting modules that target this channel)."
  type        = list(string)
}
