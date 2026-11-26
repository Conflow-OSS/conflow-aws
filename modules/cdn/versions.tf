# No version constraint here deliberately — see modules/network/versions.tf
# and IaC.md's Toolchain section. The exact pin lives only in each
# environment's root versions.tf.
#
# aws_cloudfront_distribution is a global service, managed through any
# regional provider configuration — no us-east-1 alias needed here.
terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
  }
}
