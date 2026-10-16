data "aws_ec2_managed_prefix_list" "cloudfront" {
  name = "com.amazonaws.global.cloudfront.origin-facing"
}

# Proves a request reaching the ALB came through THIS deployment's own
# CloudFront distribution — the managed prefix list above only proves it
# came through *some* CloudFront distribution, including another AWS
# customer's. Not a credential (nothing with legitimate Terraform/console
# access needs to know it) — just a shared value between modules.alb and
# modules.cdn, so a plain random_id is fine here, not a write-only secret.
resource "random_id" "alb_required_header" {
  byte_length = 32
}

locals {
  alb_required_header = {
    name  = "X-Conflow-Origin-Verify"
    value = random_id.alb_required_header.hex
  }
}

module "alb" {
  source = "../modules/alb"

  name     = local.bff_name
  internal = false

  vpc_id     = module.network.vpc_id
  subnet_ids = module.network.public_subnet_ids

  allowed_prefix_list_ids = [data.aws_ec2_managed_prefix_list.cloudfront.id]
  required_header         = local.alb_required_header

  target_groups = [
    {
      key  = "bff"
      port = var.bff_container_port
      health_check = {
        path = "/"
      }
    }
  ]

  listeners = [
    {
      port                     = 80
      protocol                 = "HTTP"
      default_target_group_key = "bff"
    }
  ]
}
