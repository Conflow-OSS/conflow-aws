# Module: elasticache-redis

## Purpose

A single Valkey (Redis-protocol-compatible) node used by BullMQ for job
queuing and by the app's SSE layer for pub/sub. Deployed as an
ElastiCache replication group, not a standalone `aws_elasticache_cluster`,
so the upgrade path to HA (add a replica, enable failover) is a tfvars
change, not a resource replacement.

## Why a replication group?

AWS's provider offers two resource types for ElastiCache:

| Resource | HA upgrade path | Failover support |
|----------|----------------|------------------|
| `aws_elasticache_cluster` | Destroy + recreate as replication group (downtime, data loss) | None |
| `aws_elasticache_replication_group` | Bump `num_cache_clusters` + enable failover in tfvars | Built-in automatic promotion |

Even with one node, the replication group is the right starting point.
If we used `aws_elasticache_cluster` and later needed HA, the resource
would have to be destroyed and recreated.

## `num_cache_clusters` and failover

`num_cache_clusters` is the total number of Valkey instances in the
group: 1 primary + (N-1) read replicas.

| `num_cache_clusters` | Topology | `automatic_failover_enabled` | Cost multiplier |
|----------------------|----------|------------------------------|-----------------|
| 1 | 1 primary, 0 replicas | must be `false` (nothing to fail over to) | 1x |
| 2 | 1 primary, 1 replica | should be `true` (~30s automatic promotion) | 2x |
| 3 | 1 primary, 2 replicas | should be `true` (failover + read scaling) | 3x |

To enable HA in the future, change two values in tfvars:

```hcl
num_cache_clusters         = 2
automatic_failover_enabled = true
```

No module code changes needed. The replication group handles the
topology change in place. When `num_cache_clusters` goes from 1 to 2,
ElastiCache creates a replica and starts replicating from the primary.

Note: the CloudWatch alarms in `infra/alerting.tf` use a hardcoded
`CacheClusterId` dimension of `"${var.name}-001"` (AWS's naming
convention for the first node). If replicas are added, alarms for the
additional nodes (`-002`, `-003`, etc.) would need to be added too.

## Resources

### `aws_elasticache_replication_group.this`

The Valkey node. Key configuration:

- **`engine = "valkey"`, `engine_version = "8.2"`** — AWS's
  Redis-protocol-compatible successor engine. Cheaper than licensed Redis
  OSS on ElastiCache, and Redis OSS is capped at engine version 7.1
  going forward. BullMQ and ioredis talk wire protocol only, so the
  engine swap is transparent to the app.
- **`num_cache_clusters = 1`** — single node, no replica. See the
  failover table above.
- **`at_rest_encryption_enabled = true`** — data on disk is encrypted
  with AWS-managed keys.
- **`transit_encryption_enabled = true`, `transit_encryption_mode =
  "required"`** — all connections must use TLS. The app connects with
  `rediss://` (note the double s). The `"required"` mode is safe to set
  at creation time for a new cluster; the two-step migration (preferred,
  then required) is only needed when converting an existing unencrypted
  cluster without downtime.
- **`auth_token_wo` / `auth_token_wo_version`** — the AUTH password.
  `auth_token_wo` is a write-only argument (OpenTofu 1.11+): its value
  is sent to the AWS API but never stored in state. Because OpenTofu has
  nothing stored to diff against, `auth_token_wo_version` is a manual
  counter that signals "the password changed, re-apply it". Bump the
  version number to rotate.

### `aws_elasticache_parameter_group.this`

A custom parameter group. ElastiCache requires engine-level settings
(like `maxmemory-policy`) to be defined in a named parameter group
object, then referenced from the replication group; there is no inline
config block for engine parameters.

- **`family = "valkey8"`** — the correct parameter group family for
  Valkey 8.x on ElastiCache. This is not auto-discovered; it must be set
  explicitly.
- **`maxmemory-policy = noeviction`** — a correctness requirement for
  BullMQ. The default policy (`volatile-lru`) silently evicts keys under
  memory pressure, which means queued jobs disappear without error. With
  `noeviction`, writes are rejected with an OOM error instead, surfacing
  as a visible failure rather than silent data loss. The alerting
  module's 80% memory alarm is the early warning before this point.

### `aws_elasticache_subnet_group.this`

Places the node in private subnets across the VPC's availability zones.
Same pattern as the RDS subnet group.

### Security group

#### `aws_security_group.this`

The Valkey node's security group. `create_before_destroy` lifecycle
avoids a window where the old SG is deleted before the new one is
attached during a replacement.

#### `aws_vpc_security_group_ingress_rule.redis` (for_each)

Inbound on port 6379 from the API's and worker's task security groups
only. Nothing else can reach Valkey.

#### `aws_vpc_security_group_egress_rule.all`

Unrestricted outbound.

## Variables

- **`auth_token_wo`** — `ephemeral = true` and `sensitive = true`.
  Ephemeral means the value exists only during the apply run and is not
  persisted in the plan file. Combined with the write-only argument on
  the resource, the password never touches state or plan artifacts at
  any point.
- **`automatic_failover_enabled`** — defaults to `false`. Its
  description notes this is deferred. Toggling it is a tfvars change,
  not a module code change.
- **`num_cache_clusters`** — defaults to 1. Must stay in sync with
  `automatic_failover_enabled` (see the table above).

## Outputs

- **`primary_endpoint`** — what the app's `REDIS_URL` hostname should
  point at.
- **`port`** — default 6379.
- **`security_group_id`** — consumed by other modules' ingress rules if
  anything else needs to reach Valkey.

## Alarms (defined in `infra/alerting.tf`)

| Alarm | Metric | Threshold | Action |
|-------|--------|-----------|--------|
| CPU | `EngineCPUUtilization` | > 75% | Check for hot keys or excessive pub/sub fan-out; scale up node type |
| Memory | `DatabaseMemoryUsagePercentage` | > 80% | Check for key accumulation; scale up node type. With `noeviction`, once memory is full writes are rejected |

Both alarms route to the shared SNS topic (Slack + email).

## Trade-offs accepted

- **Single node, no failover** — if the node dies, BullMQ queue
  processing and SSE pub/sub stop until ElastiCache replaces it
  (~minutes). Accepted because the workload tolerates brief downtime and
  a replica would double the cost.
- **`noeviction` means OOM errors, not graceful degradation** — if
  memory fills, all writes fail hard. This is intentional: silent job
  loss is worse than a loud failure. The 80% memory alarm is the safety
  net.
- **No Multi-AZ** — single node is single-AZ by definition. Same
  cost-vs-availability tradeoff as the RDS instance.
- **AUTH password, not IAM auth** — ElastiCache supports IAM
  authentication, but ioredis does not natively support the STS token
  flow it requires. Password auth with a write-only secret is simpler
  and well-supported.

## Where it breaks / how to improve

- **Engine version will go stale** — pinned at 8.2. Check for newer
  Valkey versions before applying if the config sits unused for a while.
- **No automatic backup** — ElastiCache supports daily snapshots via
  `snapshot_retention_limit`, not enabled here. Worth enabling for
  production if the queue holds in-flight jobs that cannot be re-derived
  from the database.
- **No `CurrConnections` alarm** — the alerting module watches CPU and
  memory but not connection count. Worth adding if connection leaks
  become a concern.
- **Hardcoded alarm dimension** — `CacheClusterId = "${var.name}-001"`
  in `infra/alerting.tf` works for one node but would need additional
  alarm entries if replicas are added.
- **No `maxmemory` tuning** — the actual memory limit is derived from
  the node type's available memory. ElastiCache reserves ~25% for
  overhead. If memory alarms fire frequently, check whether the node
  type's memory matches the workload's key footprint.
