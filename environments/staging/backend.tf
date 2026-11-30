# Bucket/table/KMS key come from running bootstrap/bootstrap.sh once — see
# prerequisites.md. Same bucket and table as environments/production, only
# the key differs.
terraform {
  backend "s3" {
    key            = "staging/terraform.tfstate"
    bucket         = "conflow-tofu-state"
    dynamodb_table = "conflow-tofu-locks"
    region         = "us-east-1"
    encrypt        = true

    assume_role = {
      role_arn = "arn:aws:iam::264053230204:role/conflow-tofu-deployer"
    }
  }

  # Native state encryption (OpenTofu 1.10+). Encrypts the state file
  # content *before* writing it to S3, using an AES-256-GCM envelope keyed
  # by the KMS key that bootstrap.sh created. Without this, S3 SSE decrypts
  # transparently on read, so anyone with s3:GetObject sees plaintext state
  # (secrets, outputs, resource attributes). With this, bucket access alone
  # is not enough — the caller also needs kms:Decrypt on this key.
  #
  # Both state and plan files are encrypted. A plan file contains a copy of
  # the state at plan time, so leaving it unencrypted would leak the same
  # values the state encryption protects.
  encryption {
    key_provider "aws_kms" "state_key" {
      kms_key_id = "2351efbc-e76d-4d6e-8895-27d96e271b9f"
      region     = "us-east-1"
      key_spec   = "AES_256"

      assume_role = {
        role_arn = "arn:aws:iam::264053230204:role/conflow-tofu-deployer"
      }
    }

    method "aes_gcm" "state_enc" {
      keys = key_provider.aws_kms.state_key
    }

    state {
      method = method.aes_gcm.state_enc
    }

    plan {
      method = method.aes_gcm.state_enc
    }
  }
}
