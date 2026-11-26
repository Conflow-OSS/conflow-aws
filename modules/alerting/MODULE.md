# Module: alerting

## Purpose

A reusable alerting building block: an SNS topic, a set of CloudWatch
alarms that publish to it, a Slack channel integration via AWS Chatbot,
and an optional email subscription. Instantiated multiple times at the
`infra/` layer, each scoped to a different concern (Redis health, queue
health, RDS health).

## How it's used

| Instance | Defined in | Alarms |
|----------|------------|--------|
| `module.alerting` | `infra/alerting.tf` | Valkey CPU (>75%), Valkey memory (>80%) |
| `module.queue_alerting` | `infra/alerting.tf` | SQS DLQ depth (>0) |
| `module.rds_alerting` | `infra/database.tf` | RDS CPU (>80%), freeable memory (<128MB), free storage (<2GB), read latency (>20ms), write latency (>20ms), connections (>80) |

Each instance gets its own SNS topic, Chatbot Slack config, and IAM
role. They all route to the same Slack channel and email, but the
separation keeps alarm names, metric prefixes, and IAM roles scoped per
concern.

## Resources

### `aws_sns_topic.this` (sns.tf)

The notification fan-out point. All alarms in this instance publish to
this single topic. Both delivery channels (Slack via Chatbot, email via
subscription) consume from it.

### `aws_sns_topic_subscription.email` (sns.tf)

Conditional: created only when `var.alert_email` is not null.

Important: the first `tofu apply` that creates this subscription sends
a confirmation email to the address. The subscription stays **pending**
until the recipient clicks the confirmation link. Alarms will not reach
email until confirmed. If the email address changes, the old
subscription is orphaned (stays pending or confirmed for the old
address) and the new one needs fresh confirmation.

### `aws_cloudwatch_metric_alarm.this` (alarms.tf)

A `for_each` over `var.alarms`, creating one CloudWatch alarm per
entry.

- **`alarm_actions` and `ok_actions`** — both point at the SNS topic.
  Notifications fire when an alarm triggers AND when it recovers. This
  avoids the scenario where an alarm fired hours ago but nobody noticed
  it has since resolved.
- **`alarm_description`** — included in the notification body. Each
  alarm definition in `infra/` provides an actionable description: what
  metric fired, what to check first, and what remediation to take.
- **Defaults via `optional()`** — sensible defaults for fields that
  most alarms share:

  | Field | Default | When to override |
  |-------|---------|-----------------|
  | `statistic` | `"Average"` | Use `"Minimum"` for memory/storage (a momentary dip matters more than the average) |
  | `evaluation_periods` | `3` | Use `1` for the DLQ alarm (any message is worth paging immediately) |
  | `period` | `60` (seconds) | Increase for noisy metrics that fluctuate rapidly |
  | `dimensions` | `{}` | Most alarms need this set (instance ID, cluster ID, queue name) |
  | `alarm_description` | `null` | Should always be set; a notification without context is not actionable |

### AWS Chatbot (chatbot.tf)

The Slack notification path. Three resources working together:

#### `aws_iam_role.chatbot`

The Chatbot service's IAM role, assumed by
`chatbot.amazonaws.com`.

#### `aws_iam_role_policy_attachment.chatbot_read`

`CloudWatchReadOnlyAccess` — lets Chatbot read alarm state to enrich
the Slack message with current metric values and alarm history. The
role cannot mutate anything.

#### `aws_chatbot_slack_channel_configuration.this`

Wires the SNS topic to a specific Slack channel.

- **`guardrail_policy_arns = ["ReadOnlyAccess"]`** — a critical
  security override. If left unset, AWS applies **`AdministratorAccess`**
  as the default guardrail. That would allow anyone in the Slack channel
  to run AWS CLI commands through the Chatbot with admin privileges.
  Setting `ReadOnlyAccess` locks the channel to notifications and
  read-only queries; no mutating commands can be run from Slack.
- **`logging_level = "ERROR"`** — only Chatbot errors are logged to
  CloudWatch. Keeps log costs low.

### Prerequisite: Slack workspace authorization

Before this module can create Slack channel configurations, the Slack
workspace must be authorized with AWS Chatbot. This is a one-time
manual step done in the AWS Chatbot console (Console → AWS Chatbot →
Configure new client → Slack → authorize). The `slack_team_id` variable
is the workspace ID from that authorization. If the workspace is not
authorized, `tofu apply` fails with an error about an invalid Slack
team.

## Outputs

- **`sns_topic_arn`** — the topic's ARN. Available for other resources
  to publish to the same topic if needed (e.g. a Lambda alarm source
  added later).

## Variables

- **`alarms`** — a list of alarm objects. Each alarm defines its
  metric, threshold, comparison operator, and an actionable
  `alarm_description`. The `optional()` fields have sensible defaults
  (see the table above).
- **`alert_email`** — nullable. When set, creates an SNS email
  subscription requiring manual confirmation.
- **`slack_channel_id`** — the Slack channel to receive notifications.
- **`slack_team_id`** — the authorized Slack workspace ID.

## Trade-offs accepted

- **One SNS topic per instance** — three module instances means three
  topics, three Chatbot configs, three IAM roles. Slight resource
  overhead, but alarm scoping stays clean. A single shared topic would
  couple all alarms into one blast radius and make it harder to adjust
  routing per concern later (e.g. send DLQ alerts to a different
  channel).
- **No PagerDuty/OpsGenie integration** — only Slack and email. For
  production on-call with escalation policies and incident tracking, a
  dedicated incident management platform would be more appropriate.
  The SNS topic makes this easy to add later (another subscription).
- **Static thresholds** — all alarms use fixed numeric thresholds, not
  anomaly detection. ML-based anomaly-detection alarms adapt to traffic
  patterns but cost more and can be noisy during early traffic ramp-up
  when baselines haven't stabilized.
- **Email requires manual confirmation** — the first apply does not
  complete the subscription. If nobody clicks the confirmation link,
  email notifications silently do not arrive.

## Where it breaks / how to improve

- **No meta-alarm on delivery failure** — if the SNS topic or Chatbot
  config breaks, alarms fire but no one sees them. An alarm on
  `SNS:NumberOfNotificationsFailed` would catch this.
- **No composite alarms** — each alarm fires independently. Composite
  alarms (e.g. "CPU > 80% AND connections > 80") would reduce noise
  from correlated alerts where a single root cause triggers multiple
  alarms simultaneously.
- **Chatbot guardrail could be tighter** — `ReadOnlyAccess` grants
  read access to every AWS service. A custom policy scoped to only
  `cloudwatch:Describe*` and `cloudwatch:Get*` would be more precise,
  but the risk is low since it's read-only.
- **No alarm suppression during maintenance** — deploying a new
  container version or running a database migration may briefly spike
  CPU or connection counts. Maintenance-window support (or temporarily
  disabling alarms) would prevent false notifications during planned
  activities.
- **Missing alarm coverage** — services that could benefit from alarms
  but don't have them yet: RDS Proxy (connection pressure, pinning),
  CloudFront (error rates, cache hit ratio), WAF (blocked request
  spikes), and ACM certificate expiry.
