module "chatbot_alerts" {
  source = "../modules/chatbot-slack"

  name             = "${var.name}-alerts"
  slack_channel_id = var.slack_channel_id
  slack_team_id    = var.slack_team_id

  sns_topic_arns = [
    module.rds_alerting.sns_topic_arn,
    module.redis_alerting.sns_topic_arn,
    module.queue_alerting.sns_topic_arn,
  ]
}
