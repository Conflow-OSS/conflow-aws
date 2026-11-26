# Module: sqs

## Purpose

An SQS queue for content-generation jobs, with a dead-letter queue
(DLQ) for messages that survive multiple worker process crashes. The
worker (`packages/server/src/worker/index-sqs.ts`) long-polls this
queue, processes one job at a time, and deletes the message on
completion (whether the job succeeded or failed).

## How the queue and worker interact

```
API ──enqueue──► SQS main queue ──long-poll──► Worker (Fargate)
                       │                           │
                       │ maxReceiveCount = 5        │ deletes message on
                       ▼                           │ success OR failure
                  SQS DLQ ◄────────────────────────┘
                  (only if worker process dies mid-job)
```

A message only reaches the DLQ if the worker process itself dies
mid-job (Spot reclamation, OOM kill, host failure). The worker always
deletes the message after processing, regardless of job outcome. This
is deliberate, not the typical SQS pattern — see "Why delete on
failure?" below.

## Why delete on failure?

The standard SQS pattern is to leave failed messages undeleted so they
become visible again after the visibility timeout, get redelivered up
to `maxReceiveCount` times, and then move to the DLQ. 

The worker
intentionally does not follow this pattern.

Most content-generation failures are deterministic: the LLM refused the
prompt, the template was invalid, the embedding model returned an
error. Retrying the same input produces the same failure, and each
retry costs real money in LLM API credits. 

Instead, the worker deletes
the message, marks the job as `failed` in the database, and the user
can retry via the API's retry endpoint after fixing the input or
waiting for a transient issue to resolve.

This matches BullMQ's default model (no `attempts` option set on
enqueue), so both queue backends (BullMQ and SQS) behave identically.

`maxReceiveCount` therefore only catches **infrastructure failures**
(process crash, Spot reclamation, OOM kill) where the worker dies
without reaching the delete call. 

These are non-deterministic and worth
retrying automatically. 

After 5 process deaths on the same message, it
moves to the DLQ for human investigation.

If transient LLM failures (429 rate limits, brief API outages) become
common, the right fix is retry logic inside `handleJob()` with backoff
scoped to specific error types, not SQS redelivery, because redelivery
restarts the entire job from scratch rather than retrying just the
failed step.

## Resources

### `aws_sqs_queue.this` (queue.tf)

The main job queue.

- **`visibility_timeout_seconds = 600`** (10 minutes) — when a worker
  receives a message, it becomes invisible to other workers for this
  duration. The worker's renewal loop (`VISIBILITY_RENEW_MS = 60s`)
  calls `ChangeMessageVisibility` every 60 seconds, resetting the
  10-minute clock each time. This means jobs can run for hours without
  the message becoming visible to another worker. The initial 10-minute
  timeout is a safety margin: if the renewal loop fails to fire (e.g.
  event-loop stall), there's a 10-minute buffer before the message
  reappears.
- **`redrive_policy`** — after `maxReceiveCount` deliveries (default
  5), the message moves to the DLQ. A "delivery" means SQS made the
  message visible and a worker received it. Since the worker always
  deletes on completion, redelivery only happens on process death, so
  `maxReceiveCount = 5` means "tolerate up to 4 consecutive process
  crashes on the same job before giving up".

### `aws_sqs_queue.dlq` (queue.tf)

The dead-letter queue. Minimal configuration: just a name, no
visibility timeout or redrive of its own. Messages sit here
indefinitely until a human inspects them, identifies the root cause
(usually a Spot reclamation or OOM during a particularly heavy
generation job), and redrives via the SQS console or CLI.

An alarm on this queue (`ApproximateNumberOfMessagesVisible > 0`,
`evaluation_periods = 1`) is defined in `infra/alerting.tf` via
`module.queue_alerting`. Any message arriving in the DLQ triggers a
notification immediately — there is no "a few are fine" threshold for
dead letters.

### `aws_sqs_queue_redrive_allow_policy.dlq` (queue.tf)

Controls which queues can send dead letters into this DLQ.

- **`redrivePermission = "byQueue"`** — only the main queue's ARN is
  allowed. No other queue can use this DLQ as a dump target. The
  alternative `"allowAll"` would let any queue in the account redrive
  here, which would mix unrelated failures.

## Visibility timeout and renewal flow

```
t=0s     Worker receives message, visibility timeout starts (600s)
t=60s    Renewal fires: ChangeMessageVisibility resets to 600s
t=120s   Renewal fires again: resets to 600s
  ...    (continues every 60s as long as the job runs)
t=N      Job finishes: worker deletes message, clears renewal interval
```

If the worker process dies at t=90s without deleting:
- The renewal stops firing
- At t=600s (510s after last renewal), the message becomes visible
- Another worker picks it up (delivery count increments)
- After 5 total deliveries with no deletion, the message moves to DLQ

## Outputs

- **`queue_url`** — the main queue's URL. Passed to the worker
  container as `SQS_QUEUE_URL`.
- **`queue_arn`** — used in the worker's task-role IAM policy to scope
  `sqs:ReceiveMessage`, `sqs:DeleteMessage`, and
  `sqs:ChangeMessageVisibility` to this specific queue.
- **`dlq_url`** — the DLQ's URL. Used for the CloudWatch alarm
  dimension and for manual inspection/redrive.
- **`dlq_arn`** — used in the worker's task-role IAM policy if the
  worker needs to redrive programmatically (not currently wired, but
  available).

## Variables

- **`name`** — queue name. Must match what the app expects in
  `SQS_QUEUE_URL`. The DLQ is automatically named `${name}-dlq`.
- **`visibility_timeout_seconds`** — default 600 (10 minutes). Must
  match `VISIBILITY_TIMEOUT_SECONDS` in `worker/index-sqs.ts`. If the
  worker's constant is changed, this variable must be updated to match.
- **`max_receive_count`** — default 5. How many times a message can be
  received (including the first delivery) before it moves to the DLQ.
  Only relevant when the worker process dies without deleting the
  message.

## Trade-offs accepted

- **No message retention period set** — SQS defaults to 4 days. If the
  worker is down for longer than 4 days, messages expire and are lost.
  Acceptable because the job metadata lives in the database (the queue
  message is a trigger, not the source of truth).
- **No FIFO queue** — standard SQS, not FIFO. Jobs don't need strict
  ordering. Standard queues have higher throughput and no
  deduplication overhead.
- **No server-side encryption** — SQS supports SSE-SQS and SSE-KMS.
  Not enabled because the message body contains job IDs and type/payload
  metadata, not sensitive data (the actual content is in the database).
  Worth enabling if the payload ever carries user-generated content.
- **Worker deletes on failure** — a business-logic failure (e.g. the
  LLM returned an error) does not trigger redelivery. The job is marked
  as failed in the database, and the user can retry via the API. This
  avoids infinite retry loops on deterministic failures.
- **Single consumer per message** — `MaxNumberOfMessages = 1` in the
  poll loop. The worker processes one job at a time. Scaling is
  horizontal (more Fargate tasks), not vertical (more messages per
  task).

## Where it breaks / how to improve

- **Visibility timeout / renewal constant coupling** — the SQS queue's
  `visibility_timeout_seconds` and the worker's
  `VISIBILITY_TIMEOUT_SECONDS` must match. If one changes without the
  other, either messages reappear too early (double processing) or the
  safety margin shrinks. Consider sourcing both from the same
  environment variable.
- **No message retention tuning** — the default 4-day retention may be
  too short if the worker fleet is down for maintenance. Increase
  `message_retention_seconds` (max 14 days) for production.
- **No DLQ redrive automation** — dead-lettered messages require manual
  inspection and redrive. An automated redrive (with backoff) for
  transient failures would reduce operational burden, but risks
  retrying deterministic failures.
- **No encryption at rest** — adding `sqs_managed_sse_enabled = true`
  is a one-line change with no cost, worth enabling as defence in depth.
- **DLQ has no retention limit** — messages in the DLQ sit indefinitely
  (up to the default 4-day retention). For production, consider setting
  a longer `message_retention_seconds` on the DLQ (up to 14 days) so
  dead letters survive long enough for investigation.
