# Module: alb

## Purpose

Internet-facing Application Load Balancer sitting in the public subnets.
Only the BFF sits behind it; the API uses Service Connect instead, and
the worker is not reachable at all. Creates the ALB, its listeners,
target groups, listener rules (including the secret-header gate), and
the ALB's own security group.

## Resources

### Load balancer

#### `aws_lb.this`

The ALB itself. Key configuration:

- **`internal = false`** — internet-facing, placed in the public subnets.
- **`load_balancer_type = "application"`** — Layer 7 (HTTP/HTTPS).
- Security group attached inline; see Networking below.

### Target groups

#### `aws_lb_target_group.this` (for_each)

One per entry in `var.target_groups`. Key configuration:

- **`target_type = "ip"`** — required for Fargate's `awsvpc` networking.
  Fargate registers task ENI private IPs, not EC2 instance IDs.
- **`health_check`** — configurable per target group (path, matcher,
  intervals, thresholds). The BFF's health check path should match
  whatever the BFF exposes as its readiness endpoint.
- **`name_prefix`** — capped at 6 characters (AWS limit on target group
  name prefixes); the full name goes in a `Name` tag for readability.
- **`create_before_destroy = true`** — avoids a gap where no target
  group exists during a replacement.

### Listeners and rules

#### `aws_lb_listener.this` (for_each)

One per listener configuration entry. Behaviour depends on whether
`var.required_header` is set:

- **Without `required_header`:** the listener's `default_action` forwards
  directly to the target group. Straightforward setup.
- **With `required_header`:** the listener's `default_action` is a flat
  **403 fixed-response** ("Forbidden"). The real forward only happens via
  a higher-priority listener rule (below) that checks for the header.
  Everything else (direct ALB access, scanners, another customer's
  CloudFront distribution) gets the 403.

SSL configuration:
- **`ssl_policy = "ELBSecurityPolicy-TLS13-1-2-2021-06"`** — TLS 1.3
  preferred, TLS 1.2 as floor. The most restrictive modern TLS policy
  AWS offers for ALBs.
- **`certificate_arn`** — only set for HTTPS listeners; validated by an
  input-level `condition` that rejects HTTPS listeners without a cert.

#### `aws_lb_listener_rule.required_header` (conditional, for_each)

Only exists when `var.required_header` is set. Key configuration:

- **Priority 1** — evaluated before the listener's default action.
- **`condition.http_header`** — matches a specific header name and value
  that CloudFront injects on every request it forwards to the ALB origin
  (`custom_header` block in `modules/cdn`).
- **`action = "forward"`** — routes to the target group only when the
  header matches.

This proves a request came through **this** CloudFront distribution, not
just any CloudFront distribution matching the managed prefix list. The
prefix list alone only proves "the request came from some CloudFront
distribution" because prefix lists are shared infrastructure across all
AWS customers.

### Networking

#### `aws_security_group.this`

ALB security group. `create_before_destroy = true`.

#### `aws_vpc_security_group_ingress_rule.from_prefix_lists` (for_each)

Inbound on each listener port from each managed prefix list. In
practice, this is CloudFront's
`com.amazonaws.global.cloudfront.origin-facing` prefix list, looked up
via `data.aws_ec2_managed_prefix_list` in the infra layer. AWS keeps the
prefix list updated automatically as CloudFront's IP ranges change; no
manual CIDR maintenance.

#### `aws_vpc_security_group_ingress_rule.from_cidr_blocks` (for_each)

Inbound from literal CIDR blocks. Usually empty; only set for internal
ALBs reached from known VPC ranges.

#### `aws_vpc_security_group_egress_rule.all`

Unrestricted outbound — the ALB needs to reach the BFF tasks' private
IPs in the private subnets.

## Traffic encryption between hops

The full request path and what is encrypted at each hop:

```
User --[HTTPS/TLS]--> CloudFront --[HTTP]--> ALB --[HTTP]--> BFF tasks
```

1. **User to CloudFront** — HTTPS. TLS terminated at CloudFront using
   the ACM certificate. This is the only hop that crosses the public
   internet.
2. **CloudFront to ALB** — HTTP, not HTTPS. The CDN module sets
   `origin_protocol_policy = "http-only"` on the ALB origin. CloudFront
   connects to the ALB over port 80. The ALB does not terminate TLS for
   this internal leg.
3. **ALB to BFF tasks** — HTTP. The target group protocol is HTTP. The
   ALB forwards to task ENI IPs on the container port over plain HTTP.

**Is the internal traffic encrypted at all?** AWS does not automatically
apply application-layer TLS between VPC components. However, all Fargate
tasks run on Nitro-based infrastructure, which provides **hardware-level
encryption in transit** between components within the same VPC. This is
transparent (no configuration needed), happens below the application
layer at the hypervisor/network-card level, and covers ALB-to-task
traffic. The data is encrypted in transit by Nitro, but it is not TLS;
there is no certificate, no handshake, and no application-layer
verification.

**For true end-to-end HTTPS (ALB to containers):**
- Set the target group `protocol = "HTTPS"`.
- Have the BFF container serve HTTPS on its port (e.g. Node.js
  `https.createServer` with a cert and key).
- The cert can be self-signed; the ALB does not validate backend
  certificates by default, it just encrypts the connection.
- A public CA cert or ACM is not needed for this leg.

For Conflow's current scope, Nitro encryption plus private subnets plus
security groups is sufficient. Adding TLS between ALB and BFF is a
defence-in-depth measure worth revisiting for strict compliance
requirements (PCI DSS, HIPAA, SOC2 mandating application-layer TLS on
every hop) or zero-trust postures.

## Outputs

- **`alb_arn`** / **`alb_arn_suffix`** — the ARN and its suffix form.
  `alb_arn_suffix` is specifically needed for building an
  `ALBRequestCountPerTarget` autoscaling `resource_label`.
- **`dns_name`** — the ALB's public DNS name, used as the CloudFront
  distribution's ALB origin domain.
- **`zone_id`** — the ALB's hosted zone ID (for Route53 alias records,
  not used here since DNS is on Cloudflare).
- **`security_group_id`** — consumed by `modules/ecs-service` for the
  BFF's ingress rule (allow inbound from the ALB's SG).
- **`target_group_arns`** / **`target_group_arn_suffixes`** — maps keyed
  by each target group's `key` string.

## Trade-offs accepted

- **Prefix list + secret header as a two-layer gate** — neither alone is
  sufficient. The prefix list blocks non-CloudFront traffic at the
  network layer. The secret header blocks traffic from other AWS
  customers' CloudFront distributions at the application layer.
- **HTTP between CloudFront and ALB** — the leg never leaves AWS's
  network; Nitro provides hardware-level encryption. No ACM cert needed
  on the ALB for this internal hop. See "Traffic encryption between hops"
  above for the full picture and what it would take to add
  application-layer TLS.
- **No HTTP-to-HTTPS redirect listener** — only a 443 listener exists.
  Not an issue since CloudFront handles redirect-to-HTTPS at the edge,
  and the ALB's security group only allows traffic from the CloudFront
  prefix list.

## Where it breaks / how to improve

- **No access logs** — ALB access logs (`access_logs` block pointing at
  an S3 bucket) are not enabled. Worth adding for debugging or audit
  trails; requires a separate S3 bucket with the right policy for the
  ELB service principal.
- **Single target group** — only the BFF's. If a future service needs
  ALB routing (path-based routing to separate services), the
  `target_groups` list and listener rules already support multiple target
  groups, but the composition in `infra/alb.tf` would need updating.
- **No connection idle timeout tuning** — the ALB's default idle timeout
  is 60 seconds. SSE (server-sent events) connections for generation
  progress could exceed this if there is a long pause between events.
  Tunable via `idle_timeout` on `aws_lb` if needed.
