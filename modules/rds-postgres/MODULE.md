# Module: rds-postgres

## Purpose

The single RDS PostgreSQL instance (not Aurora). Provides the database,
its subnet group, and a security group that only the RDS Proxy can reach
(not the API or worker directly). Replaced Aurora Serverless v2 after RDS
Proxy made scale-to-zero irrelevant to the architecture.

## Resources

### `aws_db_instance.this`

The Postgres instance. Key configuration:

- **`engine_version = "18.4"`** — latest RDS Postgres as of 2026-10.
  pgvector 0.8.1 is supported from 18.1 onward. Verify no newer minor
  exists before applying if the config sits unused for a while.
- **`manage_master_user_password = true`** — AWS creates and
  auto-rotates the master password in its own Secrets Manager secret.
  OpenTofu never sees or stores the password. The proxy and app both
  authenticate using this same AWS-managed secret.
- **`storage_type = "gp3"`, `storage_encrypted = true`** — gp3 gives a
  baseline of 3000 IOPS and 125 MiB/s throughput at no extra cost.
  Encryption at rest with AWS-managed keys.
- **`allocated_storage` / `max_allocated_storage`** — initial size and
  the ceiling for storage autoscaling. RDS automatically scales storage
  up when free space drops below 10% and certain other conditions are
  met. It never scales back down. Once `max_allocated_storage` is
  reached, scaling stops and the free-storage CloudWatch alarm fires,
  requiring a human to approve a higher limit (raise
  `rds_max_allocated_storage` in tfvars). Set both to the same value to
  disable autoscaling.
- **`performance_insights_enabled = true`** — free for 7-day retention
  on t4g instances. Gives per-query latency, wait events, and top SQL
  via the Performance Insights dashboard and API. This is the only way
  to get query-level p95 latency; the default CloudWatch metrics only
  provide `ReadLatency`/`WriteLatency` (average per-IO-operation latency
  at the storage level, not query level).
- **`db_name = "conflow"`** — creates the database at provision time.
  The app's own `migrate` step handles schema creation and extensions
  (including `CREATE EXTENSION IF NOT EXISTS vector` for pgvector).
- **`deletion_protection` / `skip_final_snapshot`** — toggled per
  environment. Staging: off / true (fast teardown). Production: on /
  false (safety). `final_snapshot_identifier` is only set when
  `skip_final_snapshot = false`.
- **`apply_immediately = false`** — engine and instance-class changes
  wait for the maintenance window. Safer for production, but means
  parameter changes are not visible immediately.

### `aws_db_subnet_group.this`

Places the instance in private subnets across at least 2 AZs. AWS
requires multi-AZ subnet groups even for single-AZ instances.

### `aws_security_group.this`

Instance security group.

### `aws_vpc_security_group_ingress_rule.postgres` (for_each)

Inbound on port 5432 only from `var.allowed_security_group_ids`, which
is the **RDS Proxy's** security group, not the API's or worker's task
SGs. Everything goes through the proxy; nothing talks to the instance
directly.

### `aws_vpc_security_group_egress_rule.all`

Unrestricted outbound. RDS needs outbound for AWS-managed features
(Secrets Manager rotation, enhanced monitoring agent, etc.).

## Monitoring

### Default CloudWatch metrics (free, from the hypervisor)

Collected at 1-minute granularity. Sufficient for scaling decisions and
the alarms defined in `infra/database.tf`:

- **`CPUUtilization`** — percentage. Alarm threshold: 80%.
- **`FreeableMemory`** — bytes. Alarm threshold: 128 MB.
- **`FreeStorageSpace`** — bytes. Alarm threshold: 2 GB (also the
  "storage autoscaling has hit its ceiling" signal).
- **`ReadLatency` / `WriteLatency`** — average per-IO-operation latency
  at the storage level (seconds). Alarm threshold: 20ms.
- **`DatabaseConnections`** — count. Alarm threshold: 80.

### Performance Insights (free for 7-day retention on t4g)

Gives per-query latency, wait events, and top SQL. Accessed via the PI
dashboard or API. PI metrics are not directly available as CloudWatch
metrics for alarming; they are a diagnostic tool used *after* a
CloudWatch alarm fires to identify which queries are responsible.

### Enhanced monitoring (not enabled)

Adds OS-level metrics (per-process CPU, memory breakdown, file system
usage, load average) at up to 1-second granularity. Costs ~$0.75/month
at 60-second intervals. Useful for diagnosing *why* CPU is high, but
not needed for the "should I scale" decision. The default
hypervisor-level metrics cover that.

## Alarms (defined in `infra/database.tf`)

Each alarm routes to the shared SNS topic for Slack and email
notifications. Every alarm carries an `alarm_description` explaining
what fired and what action to take:

| Alarm | Metric | Threshold | Action |
|-------|--------|-----------|--------|
| CPU | `CPUUtilization` | > 80% | Check slow queries in PI; scale up instance class |
| Memory | `FreeableMemory` | < 128 MB | Check connection growth / memory-heavy queries; scale up instance class |
| Storage | `FreeStorageSpace` | < 2 GB | Raise `rds_max_allocated_storage` or investigate data growth |
| Read latency | `ReadLatency` | > 20ms avg | Check for missing indexes / full scans in PI |
| Write latency | `WriteLatency` | > 20ms avg | Check lock contention / batch writes in PI |
| Connections | `DatabaseConnections` | > 80 | Check for connection leaks or RDS Proxy misconfiguration |

## Outputs

- **`identifier`** — consumed by `modules/rds-proxy` to register this
  instance as its target, and by CloudWatch alarm dimensions.
- **`endpoint`** — the instance's direct endpoint. Not what the app
  should connect to; the app connects to the proxy's endpoint instead.
- **`port`** / **`database_name`** — wired into the container's env
  vars for `DATABASE_URL` assembly.
- **`security_group_id`** — consumed by the proxy module's ingress
  rules (the proxy's SG is what gets allowed in here, not the
  API's/worker's).
- **`master_user_secret_arn`** — the AWS-managed secret holding the
  master password. Consumed by the proxy module for its own
  authentication to the instance.

## Trade-offs accepted

- **No Multi-AZ deployment** — single-AZ instance. A failover replica
  would roughly double the instance cost. Accepted because the workload
  tolerates minutes of downtime during a manual recovery.
- **No automated backup tuning** — RDS defaults to 7-day automated
  backups with a randomly chosen backup window, which is fine for now.
  Can be tuned with `backup_retention_period` and `backup_window`.
- **`apply_immediately = false`** — engine and instance-class changes
  wait for the next maintenance window. Safer for production, but means
  scaling up is not instant.
- **Storage autoscaling never scales down** — an RDS limitation. Once
  storage grows, it stays that size even if data is deleted. Acceptable
  for a workload where data only grows, but worth knowing.

## Where it breaks / how to improve

- **Engine version will go stale** — pinned at 18.4. RDS releases new
  minors. Check before applying if the config sits unused.
- **No enhanced monitoring** — `monitoring_interval` is unset (no
  OS-level metrics). Enabling it at 60s costs ~$0.75/month and gives
  per-process CPU/memory/IO visibility, useful for deep diagnostics.
- **No Multi-AZ for HA** — adding `multi_az = true` on the instance
  gives automatic failover (~30s) but doubles the cost. Worth revisiting
  for production if downtime tolerance tightens.
- **Connection alarm threshold is static** — the 80-connection threshold
  may not match the actual `max_connections` for the chosen instance
  class (t4g.micro allows ~80-110 depending on memory). Revisit when
  scaling up the instance class.
