# Module: rds-proxy

## Purpose

RDS Proxy sits between the API/worker and the Postgres instance. It
pools and multiplexes database connections, so short-lived Fargate tasks
(scaling up/down, Spot reclamations) do not exhaust the instance's
connection limit. The app connects to the proxy's endpoint instead of
the instance's; same username and password, different hostname.

## Resources

### `aws_db_proxy.this`

The proxy itself. Key configuration:

- **`engine_family = "POSTGRESQL"`** — must match the backend instance's
  engine.
- **`require_tls = true`** — all connections from the API/worker to the
  proxy are encrypted. The app's `DATABASE_URL` does not need to change;
  the `postgres://` scheme works because the proxy handles the TLS
  upgrade transparently when `sslmode` is unset or `prefer` (the default
  for most Postgres clients).
- **`auth { auth_scheme = "SECRETS", iam_auth = "DISABLED" }`** — the
  proxy authenticates to the instance using the AWS-managed master-user
  secret. `iam_auth = "DISABLED"` means the app authenticates to the
  proxy with a password (from that same secret), not with IAM. IAM auth
  would require the app to call STS for a token on every connection,
  adding latency and complexity.
- **`client_password_auth_type = "POSTGRES_SCRAM_SHA_256"`** — the most
  secure password auth method Postgres supports.

### `aws_db_proxy_default_target_group.this`

Every proxy has exactly one default target group. Key points:

- No connection-pool tuning is set here; AWS defaults are used
  (`max_connections_percent = 100`, `max_idle_connections_percent = 50`).
  Tunable later with real usage data.
- **`replace_triggered_by = [aws_db_proxy.this.id]`** — if the proxy
  itself is replaced, force-replace the target group too (they are
  tightly coupled).

### `aws_db_proxy_target.this`

Registers the RDS instance as the target behind the proxy. This is a
**separate resource** from the target group — easy to miss, since the
target group's own docs do not mention it at all. Same
`replace_triggered_by` lifecycle as the target group.

### IAM

#### `aws_iam_role.this`

The proxy's own IAM role, assumed by `rds.amazonaws.com`.

#### `aws_iam_role_policy.secrets`

Exactly one permission: `secretsmanager:GetSecretValue` scoped to the
master-user secret ARN. This is how the proxy reads the password to
authenticate to the backend instance. Least-privilege by construction;
it cannot read any other secret.

### Networking

#### `aws_security_group.this`

The proxy's security group. This is a **standalone resource with no
dependency on the proxy or target resources in `proxy.tf`**. That
matters for how `infra/database.tf` wires the two modules together:

- `modules/rds-postgres` needs this security group's ID for its ingress
  rule (only the proxy can reach the instance).
- `proxy.tf`'s resources need `rds-postgres`'s instance identifier and
  secret ARN.

Two separate resources referencing each other's module outputs in
opposite directions is not a cycle (OpenTofu's dependency graph is
per-resource, not per-module) as long as neither individual resource
depends on the other, which is the case here because this security
group does not reference anything from `proxy.tf`.

#### `aws_vpc_security_group_ingress_rule.postgres` (for_each)

Inbound on port 5432 from the API's and worker's task security groups.
The underlying RDS instance's own SG, in turn, only accepts inbound from
**this** proxy SG, not from the API's or worker's SGs directly.

#### `aws_vpc_security_group_egress_rule.all`

Unrestricted outbound — the proxy needs to reach the RDS instance and
Secrets Manager.

## Outputs

- **`endpoint`** — what the app's `DB_HOST` should point at. Not the
  instance's own endpoint.
- **`security_group_id`** — consumed in two places: by
  `modules/rds-postgres` for its ingress rule (allowing only this proxy
  to reach the instance), and by `infra/database.tf` for wiring.

## Trade-offs accepted

- **No connection-pool tuning** — AWS defaults are used.
  `max_connections_percent = 100` means the proxy can use all of the
  instance's available connections. Fine for current load; worth
  profiling under real traffic.
- **IAM auth disabled** — password-based auth is simpler and does not
  add STS latency per connection. The tradeoff is that the password
  exists as a secret (AWS-managed, auto-rotated) rather than being
  ephemeral IAM tokens.
- **No pinning configuration** — certain Postgres features (prepared
  statements, advisory locks, SET commands) cause the proxy to "pin" a
  session to a backend connection, reducing pooling effectiveness. The
  app's claim/lease model deliberately avoids held advisory locks
  (replaced in commits `a8b4b12` + `ff06802`), so pinning should be
  minimal.

## Where it breaks / how to improve

- **No CloudWatch alarms on the proxy** —
  `DatabaseConnectionsCurrentlyBorrowed`,
  `DatabaseConnectionsCurrentlySessionPinned`, and
  `QueryDatabaseResponseLatency` are all available as CloudWatch metrics
  for RDS Proxy. Worth wiring into `modules/alerting` to catch
  connection pressure or unexpected pinning.
- **No `idle_client_timeout` tuning** — defaults to 1800s (30 minutes).
  If idle connections from the app pile up, lowering this would free
  proxy-side resources sooner.
- **Single-AZ concern** — the proxy itself spans the subnets it is given
  (multi-AZ), but its single backend instance is single-AZ. If the
  instance's AZ goes down, the proxy has nothing to route to. This is an
  instance-level limitation, not a proxy limitation; fix it by enabling
  `multi_az = true` on the RDS instance.
