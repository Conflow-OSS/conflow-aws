# Module: ecs-service

## Purpose

Reusable module called three times (BFF, API, worker) with different
inputs, not three separate modules. Creates a Fargate service, its task
definition, two IAM roles (execution + task), a security group, a
CloudWatch log group, and autoscaling policies. The differences between
services (ALB vs Service Connect vs neither, FARGATE vs Spot mix, which
autoscaling metrics) are all just different variable values passed to the
same module.

## Resources

### Compute

#### `aws_ecs_task_definition.this`

Fargate task definition (`awsvpc` network mode), one container per task.
Key configuration:

- **`execution_role_arn`** — points at the execution role (see IAM
  below). Used by the ECS agent, not the container.
- **`task_role_arn`** — points at the task role (see IAM below). Used by
  the running container's own AWS SDK calls.
- **`command`** — nullable. `null` keeps the image's default CMD (the
  API's `server.js`); the worker overrides it with the SQS entrypoint
  wrapped in the `entrypoint_prelude` shell (assembles DATABASE_URL,
  REDIS_URL, and GOOGLE_APPLICATION_CREDENTIALS at container start).
- **`stop_timeout`** — nullable. Only set explicitly for the worker (30s,
  matching Fargate's platform default, but documented rather than
  implicit).
- **`secrets`** — map of env var name to Secrets Manager ARN. The
  execution role fetches these before the container starts, so the
  container sees them as plain env vars. The app never calls the Secrets
  Manager API directly.
- **`portMappings`** — always includes a named port entry.
  `appProtocol = "http"` is required for Service Connect's RequestCount
  and HTTPCode_Target_* metrics to be emitted at all, not just
  descriptive.

#### `aws_ecs_service.this`

The service itself. Key configuration:

- **`capacity_provider_strategy`** — dynamic block; each service passes
  its own mix. Default is 100% FARGATE on-demand. The worker overrides
  with `{FARGATE, base=1, weight=1}` + `{FARGATE_SPOT, base=0, weight=4}`.
- **`load_balancer`** — dynamic block. Only the BFF sets it (pointing at
  the ALB's target group). Null means no ALB attachment.
- **`service_connect_configuration`** — dynamic block with a nested
  dynamic `service` block:
  - **API**: passes `port_name` to expose itself as a private DNS name
    other services can resolve.
  - **BFF**: passes only the namespace ARN (client-only; joins the
    namespace so it can resolve the API's name, but exposes nothing of
    its own). ECS Service Connect requires the calling service to carry
    its own `service_connect_configuration` too, just without a `service`
    block.
  - **Worker**: passes null (not in the namespace at all).
- **`deployment_circuit_breaker`** — enabled with `rollback = true`. If a
  new deployment fails health checks, ECS automatically rolls back to the
  last working task definition instead of leaving the service stuck in a
  failed state.
- **`lifecycle { ignore_changes = [desired_count] }`** — once the
  autoscaling target exists, Application Auto Scaling owns
  `desired_count`. Without this, every `tofu apply` would fight the
  autoscaler back to `min_count`.

### Autoscaling

#### `aws_appautoscaling_target.this`

Registers the service as a scalable target with min/max task count bounds.

#### `aws_appautoscaling_policy.this` (for_each)

One target-tracking policy per entry in `var.autoscaling_metrics`.
Supports three metric types via dynamic blocks:

- **`cpu`** — predefined `ECSServiceAverageCPUUtilization`. Needs only
  `target_value`.
- **`alb_request_count`** — predefined `ALBRequestCountPerTarget`. Needs
  `target_value` and `resource_label`
  (`<alb-arn-suffix>/<target-group-arn-suffix>`).
- **`custom_cloudwatch`** — customized metric specification. This is how
  Service Connect's `RequestCount` (for the API) and SQS's
  `ApproximateNumberOfMessagesVisible` (for the worker) are wired in.

Passing 2 entries (e.g. CPU + ALB request count for the BFF) runs both
policies simultaneously; at any given moment, the one that wants more
tasks wins.

### IAM

Two separate roles per service, split by who assumes them and what they
need:

#### Execution role (`aws_iam_role.execution`)

Assumed by the **ECS agent** (not the container) to pull the image from
ECR, write container logs to CloudWatch, and fetch Secrets Manager values
that get injected as env vars before the container starts.

- **`aws_iam_role_policy_attachment.execution`** — attaches
  `AmazonECSTaskExecutionRolePolicy` (ECR image pull + CloudWatch log
  write permissions).
- **`aws_iam_role_policy.secrets`** (conditional) —
  `secretsmanager:GetSecretValue` scoped to exactly the secret ARNs this
  service was handed. Only created if the service has secrets. The BFF
  can read `api-token`; the API can read both `api-token` and
  `external-api-credentials`; the worker can read
  `external-api-credentials`.

#### Task role (`aws_iam_role.task`)

Assumed by the **running container's** own AWS SDK calls. Has no ECR
pull, no CloudWatch log write, no Secrets Manager access — those belong
to the execution role.

- **`aws_iam_role_policy.extra`** (conditional) — the caller-provided
  `task_role_policy_json` for service-specific runtime permissions (S3
  object access for the API/worker, SQS send/receive for both). Only one
  policy document per service; the caller merges multiple statements into
  one document before passing it.

**Why two roles, not one:** The container itself never needs to pull
images from ECR, write to CloudWatch Logs, or fetch secrets from Secrets
Manager (the ECS agent does all three before the container starts). A
single shared role would give the container unnecessary access to those
services. Splitting them is strict least-privilege: the execution role
has no S3/SQS access, and the task role has no ECR/logs/secrets access.

### Networking

#### `aws_security_group.this`

Task security group. `create_before_destroy = true` avoids a brief window
where tasks have no SG during a replacement.

#### `aws_vpc_security_group_ingress_rule.from_allowed` (for_each)

Inbound on `container_port` from each SG in
`var.ingress_security_group_ids`:
- **BFF**: allows inbound from the ALB's SG.
- **API**: allows inbound from the BFF's task SG.
- **Worker**: empty list (nothing reaches it; it only initiates
  connections).

#### `aws_vpc_security_group_egress_rule.all`

Unrestricted outbound (`0.0.0.0/0`). All three services need outbound
(NAT for external APIs, S3 endpoint, RDS Proxy, ElastiCache).

### Logging

#### `aws_cloudwatch_log_group.this`

Log group at `/ecs/<service-name>`, 30-day retention by default. The task
definition's `awslogs` log driver points here; logs are written by the
ECS agent (via the execution role), not by the container's own SDK calls.

## Outputs

- **`service_name`** — the ECS service name.
- **`security_group_id`** — consumed by other modules' ingress rules
  (e.g. the API's SG is allowed inbound from the BFF's SG).
- **`execution_role_arn`** — the ECS agent's role.
- **`task_role_arn`** — the running container's role.
- **`log_group_name`** — the CloudWatch log group name.

## Trade-offs accepted

- **Unrestricted egress** — all outbound is allowed. Tighter egress (only
  to specific SG IDs, endpoint prefix lists, and NAT) would be more
  secure but significantly more complex to maintain and would break any
  time a new external dependency is added.
- **One `task_role_policy_json` input** — the caller must merge all extra
  statements into one policy document. Cleaner than accepting a list of
  policies, but slightly more work at the call site in `infra/`.
- **Dynamic blocks for three different service shapes** — keeps one
  module instead of three, at the cost of nullable variables and
  conditional blocks. The alternative (three separate modules sharing
  copy-pasted code) would be worse to maintain.

## Where it breaks / how to improve

- **No ECS Exec support** — `enable_execute_command` on the service and
  SSM permissions on the task role are not present. Needed for
  interactive debugging on Fargate.
- **Egress could be tightened** — particularly for the BFF, which only
  needs to reach the API via Service Connect (internal) and has no
  external API dependencies.
- **No task-level `ephemeral_storage` override** — Fargate defaults to
  20 GiB. If a service ever needs more (large model responses cached to
  disk), this needs an explicit block on the task definition.
- **ECR pull-through cache permissions** — the execution role gets
  `AmazonECSTaskExecutionRolePolicy` which covers standard ECR pulls, but
  pull-through caching additionally needs `ecr:CreateRepository` and
  `ecr:BatchImportUpstreamImage` scoped to the `ghcr/*` namespace. These
  are currently passed via `task_role_policy_json` from the infra layer
  but belong on the execution role; consider a dedicated
  `execution_role_policy_json` input for this.
