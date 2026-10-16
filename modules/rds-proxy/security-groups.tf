# This security group is a standalone resource with no dependency on the
# proxy/target resources in proxy.tf — that matters for how infra/database.tf
# wires this module together with modules/rds-postgres: rds-postgres's
# ingress rule needs THIS security group's id, while proxy.tf's resources
# need rds-postgres's instance identifier and secret ARN. Two separate
# resources referencing each other's module outputs in opposite directions
# isn't a cycle (OpenTofu's graph is per-resource, not per-module) as long
# as neither individual resource depends on the other — which is the case
# here, since this security group doesn't reference anything from proxy.tf.
resource "aws_security_group" "this" {
  name_prefix = "${var.name}-rds-proxy-"
  description = "RDS Proxy for ${var.name}"
  vpc_id      = var.vpc_id

  tags = { Name = "${var.name}-rds-proxy" }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "postgres" {
  for_each = toset(var.allowed_security_group_ids)

  security_group_id            = aws_security_group.this.id
  referenced_security_group_id = each.value
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.this.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}
