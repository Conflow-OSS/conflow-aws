# Module: ecs-cluster

## Purpose

One ECS cluster per environment, shared by all three services (BFF, API,
worker). The cluster itself is a grouping construct and costs nothing on
its own; the real compute configuration lives in `modules/ecs-service`.
This module only creates the cluster and makes both Fargate capacity
providers available for individual services to choose from.

## Resources

### `aws_ecs_cluster.this`

The cluster resource. Key configuration:

- **`containerInsights`** — enabled by default
  (`var.enable_container_insights`). Gives per-task CPU, memory, and
  network metrics in CloudWatch. Costs ~$0.01 per metric per month; the
  cluster itself is free, you pay only for the Fargate tasks running
  inside it.

### `aws_ecs_cluster_capacity_providers.this`

Associates both `FARGATE` and `FARGATE_SPOT` with the cluster. Key
points:

- This does not decide which capacity provider any service uses; it only
  makes both available as options.
- Each `modules/ecs-service` call picks its own mix via
  `capacity_provider_strategy` (e.g. the BFF/API use 100% on-demand
  FARGATE; the worker uses a base-1 on-demand plus weight-4 FARGATE_SPOT
  mix).
- No cluster-level default strategy is set, so every service must declare
  one explicitly. This is intentional: a missing declaration fails the
  plan rather than silently falling back to a default that might be wrong
  for that service.

## Outputs

- **`cluster_id`** / **`cluster_name`** / **`cluster_arn`** — consumed by
  `modules/ecs-service` to place services inside this cluster. The plain
  `cluster_name` (not ARN) is specifically needed by Application Auto
  Scaling's `resource_id` format (`service/<cluster-name>/<service-name>`).

## Trade-offs accepted

- **One cluster for everything** — simpler, and there is no isolation
  benefit from separate clusters for Fargate workloads (Fargate tasks are
  already VM-isolated by AWS). Multiple clusters would only add naming
  complexity with no security gain.
- **Container Insights on by default** — adds cost per metric. Can be
  turned off via `enable_container_insights = false` if the CloudWatch
  bill matters more than the visibility.

## Where it breaks / how to improve

- **No `execute_command_configuration`** — ECS Exec (shell into a running
  container for debugging) requires this block on the cluster plus
  `enable_execute_command = true` on each service. Not configured here;
  adding it would also require changes in `modules/ecs-service` and
  appropriate IAM permissions (SSM) on each service's task role.
- **No cluster-level default capacity provider strategy** — deliberate
  (each service picks its own), but means a future fourth service with no
  explicit strategy would fail at plan time rather than silently falling
  back to an unintended default. That is the safer failure mode.
