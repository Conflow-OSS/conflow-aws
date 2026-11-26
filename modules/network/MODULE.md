# Module: network

## Purpose

Creates the VPC, public and private subnets across multiple availability
zones, a NAT Gateway for outbound internet from private subnets, and an S3
Gateway VPC Endpoint. Every other module in the stack places its resources
inside this network.

## Resources

### `data.aws_availability_zones.available`

Discovers which AZs are usable in the current region at plan time, then
slices the list to `var.az_count` (default 2). This keeps the module
region-agnostic; no AZ names are ever hardcoded.

### `locals.private_subnets` / `locals.public_subnets`

Carves /24 subnets out of the VPC CIDR using `cidrsubnet(var.cidr, 8, i)`.
Private subnets come first (indices 0 to az_count-1), public subnets
follow (indices az_count to 2*az_count-1).

**Example** (vpc_cidr = `10.0.0.0/16`, az_count = 2):

| Subnet    | Index | CIDR           | AZ        |
|-----------|-------|----------------|-----------|
| private-0 | 0     | `10.0.0.0/24`  | us-east-1a |
| private-1 | 1     | `10.0.1.0/24`  | us-east-1b |
| public-0  | 2     | `10.0.2.0/24`  | us-east-1a |
| public-1  | 3     | `10.0.3.0/24`  | us-east-1b |

Each /24 provides 254 usable IPs, which is more than enough for Fargate
tasks (one ENI per task).

### `module.vpc` (terraform-aws-modules/vpc/aws v6.7.3)

The VPC itself, using the widely-adopted community module. Key
configuration:

- **`enable_nat_gateway = true`** — provisions at least one NAT Gateway
  for private-subnet outbound internet (Vertex AI, Voyage, Imejis calls).
- **`single_nat_gateway = true`** — creates exactly one NAT Gateway in one
  AZ, shared by all private subnets. When this is true, the module
  short-circuits and `one_nat_gateway_per_az` is never evaluated.
- **`one_nat_gateway_per_az = false`** — set explicitly for readability
  even though `single_nat_gateway = true` already overrides it. See the
  NAT Gateway modes table below for how these two interact.
- **`enable_dns_hostnames = true` / `enable_dns_support = true`** — both
  required by RDS (endpoint resolution) and ECS Service Connect (private
  DNS names).

**What "public" vs "private" actually means:** The module doesn't
distinguish subnets by name; it distinguishes them by routing:

- **Public subnets** get a route table with `0.0.0.0/0 -> Internet
  Gateway` and `map_public_ip_on_launch = true`. The ALB and NAT Gateway
  sit here.
- **Private subnets** get a route table with `0.0.0.0/0 -> NAT Gateway`
  (which itself lives in a public subnet). No public IPs. Fargate tasks,
  RDS, RDS Proxy, and ElastiCache live here. They can reach the internet
  through the NAT, but nothing on the internet can initiate a connection
  to them.

The module creates all of this internally (IGW, NAT, both sets of route
tables, route table associations). We pass CIDR lists in and get subnet
IDs out.

**NAT Gateway modes** (how the two booleans interact):

| `single_nat_gateway` | `one_nat_gateway_per_az` | Result                          |
|----------------------|--------------------------|---------------------------------|
| `true`               | (ignored)                | 1 NAT total, cheapest, single-AZ dependency |
| `false`              | `false`                  | 1 NAT per private subnet (equals az_count here since there's one private subnet per AZ) |
| `false`              | `true`                   | 1 NAT per AZ, the HA option, explicitly one per AZ regardless of subnet count |

To enable HA NAT, set `single_nat_gateway = false` in tfvars. In our case
(one private subnet per AZ), `one_nat_gateway_per_az = false` or `true`
would produce the same 2-NAT result, but `true` is the clearer signal:
"one NAT per AZ, regardless of subnet count."

### `module.vpc_endpoints` (same community module's vpc-endpoints submodule)

An S3 Gateway VPC Endpoint associated with the private route tables. Key
points:

- **Free** — Gateway Endpoints have no hourly or per-GB charge, unlike
  Interface Endpoints.
- Keeps all API/worker to S3 traffic (card image reads and writes) off
  the NAT Gateway entirely; a more-specific route (`pl-xxxx -> vpce-xxxx`)
  in the private route tables sends S3-bound traffic straight to S3
  without touching the NAT.
- It is a route-table-level mechanism, not a security group concern;
  nothing in the security group rules references it.

## Outputs

- **`vpc_id`** — consumed by every other module to place security groups
  and resources inside this VPC.
- **`public_subnet_ids` / `private_subnet_ids`** — lists of AWS subnet
  IDs (e.g. `["subnet-0a1b2c...", "subnet-6a7b8c..."]`), not CIDRs.
  Every downstream module (ECS, ALB, RDS, ElastiCache) uses these to
  place resources in the right subnets.
- **`private_route_table_ids`** — needed if anything later adds its own
  VPC endpoint or custom route.

## Trade-offs accepted

- **Single NAT Gateway** — both AZs' private subnets route through one
  NAT in one AZ. If that AZ goes down, outbound internet breaks for all
  tasks. Accepted because a second NAT would roughly double NAT cost
  (~$32/month each) for a workload that is not latency-critical enough to
  justify it.
- **Community VPC module** — brings in a large dependency tree (visible
  in `.terraform/modules`). The alternative is hand-writing ~15 resources
  (VPC, subnets, IGW, NAT, route tables, associations). The module is
  well-maintained, widely used, and pinned at v6.7.3; it is the one
  external module in the entire stack.

## Where it breaks / how to improve

- **NAT single-AZ outage** — fix by setting `single_nat_gateway = false`
  in the environment's tfvars. The module already supports it; no code
  change needed, just the cost decision.
- **No VPC Flow Logs** — the community module supports them
  (`enable_flow_log = true`), just not enabled here. Worth adding for
  network-level audit trails or compliance requirements.
- **Subnet sizing is fixed at /24** — 254 IPs per subnet. Fine for
  Fargate tasks, but if the VPC is ever shared with other workloads the
  flat `cidrsubnet` scheme does not leave room for additional tiers
  without reworking the CIDR math.
