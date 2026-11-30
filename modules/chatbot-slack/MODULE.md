# chatbot-slack

Creates one AWS Chatbot (Amazon Q Developer in chat applications) Slack
channel configuration with its own IAM role. 

Each instance maps one
Slack channel to one or more SNS topics.

## Why a separate module

AWS Chatbot enforces one configuration per Slack channel per AWS
account. 

If each alerting module created its own channel configuration,
multiple modules targeting the same channel would conflict. 

This module
centralises channel configuration at the infra layer, where all SNS
topic ARNs are available, while alerting modules stay focused on alarms
and SNS topics.

## Resources

| Resource | Purpose |
|----------|---------|
| `aws_iam_role.this` | Service role assumed by `chatbot.amazonaws.com` |
| `aws_iam_role_policy_attachment.read_only` | Grants `CloudWatchReadOnlyAccess` so Chatbot can enrich Slack messages with alarm state |
| `aws_chatbot_slack_channel_configuration.this` | Subscribes the Slack channel to the listed SNS topics |

## Guardrail policy

The channel configuration's `guardrail_policy_arns` is set to
`ReadOnlyAccess`. 

AWS applies `AdministratorAccess` by default if this
field is left unset, which would allow running AWS CLI commands from the
Slack channel with admin privileges. 

Since this channel only relays
alarm notifications (no interactive commands), read-only is the
appropriate guardrail.

## Inputs

| Variable | Required | Description |
|----------|----------|-------------|
| `name` | yes | Configuration name and IAM role prefix |
| `slack_channel_id` | yes | Slack channel ID (one config per channel per account) |
| `slack_team_id` | yes | Slack workspace ID (must be authorized in AWS Chatbot console first) |
| `sns_topic_arns` | yes | SNS topics this channel receives notifications from |

## Outputs

| Output | Description |
|--------|-------------|
| `configuration_arn` | The chatbot channel configuration ARN |

## Prerequisites

The Slack workspace must be authorized with the AWS account via the
AWS Chatbot console (Amazon Q Developer in chat applications) before
this resource can be created. 

This is a one-time manual OAuth step
that cannot be done via IaC.

## Trade-offs

- **One IAM role per channel** — each module instance creates its own
  IAM role. These could be shared, but the per-channel isolation is
  cleaner (a channel's permissions can be changed without affecting
  others) and the cost is zero (IAM roles are free).
- **No logging beyond ERROR** — `logging_level = "ERROR"` keeps
  CloudWatch log noise low. Set to `INFO` if debugging delivery issues
  (e.g. messages not arriving in Slack despite alarm state changes).

## Where it breaks

- **Workspace not authorized** — if the Slack workspace has not been
  authorized via the AWS Console, every apply fails with
  `InvalidRequestException`. The fix is the console OAuth flow; there
  is no CLI or IaC equivalent.
- **Channel already configured** — if another resource or manual
  configuration already exists for the same Slack channel in this
  account, creation fails with a 400 or 409. Delete or import the
  existing configuration first.
