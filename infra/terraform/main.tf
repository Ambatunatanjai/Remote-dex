terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.0"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project   = "bwpennydesk"
      ManagedBy = "terraform"
    }
  }
}

data "aws_caller_identity" "current" {}

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

data "aws_ssm_parameter" "windows_ami" {
  name = "/aws/service/ami-windows-latest/Windows_Server-2022-English-Full-Base"
}

locals {
  bucket_name = var.backup_bucket != "" ? var.backup_bucket : "penny-rdp-backups-${data.aws_caller_identity.current.account_id}"
}

# ---------------------------------------------------------------------------
# Persistent backup storage. This bucket survives instance replacement: it is
# the whole point of the backup design (the VM disk does not survive).
# ---------------------------------------------------------------------------
resource "aws_s3_bucket" "backups" {
  bucket = local.bucket_name
}

resource "aws_s3_bucket_versioning" "backups" {
  bucket = aws_s3_bucket.backups.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "backups" {
  bucket = aws_s3_bucket.backups.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "backups" {
  bucket                  = aws_s3_bucket.backups.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "backups" {
  bucket = aws_s3_bucket.backups.id

  rule {
    id     = "expire-old-backups"
    status = "Enabled"

    filter {
      prefix = "backups/"
    }

    expiration {
      days = 90
    }

    noncurrent_version_expiration {
      noncurrent_days = 30
    }
  }
}

# Scripts bundle the guest downloads at first boot (config + code, no secrets).
data "archive_file" "scripts" {
  type        = "zip"
  source_dir  = "${path.module}/../../scripts"
  output_path = "${path.module}/build/scripts.zip"
}

resource "aws_s3_object" "scripts" {
  bucket = aws_s3_bucket.backups.id
  key    = "scripts/scripts.zip"
  source = data.archive_file.scripts.output_path
  etag   = filemd5(data.archive_file.scripts.output_path)
}

# ---------------------------------------------------------------------------
# SSM parameters: the ONLY channel through which secrets reach the guest.
# ---------------------------------------------------------------------------
resource "aws_ssm_parameter" "bucket" {
  name  = "/penny-rdp/bucket"
  type  = "String"
  value = aws_s3_bucket.backups.id
}

resource "aws_ssm_parameter" "username" {
  name  = "/penny-rdp/username"
  type  = "String"
  value = var.rdp_username
}

resource "aws_ssm_parameter" "operator_cidr" {
  name  = "/penny-rdp/operator-cidr"
  type  = "String"
  value = var.operator_cidr
}

resource "aws_ssm_parameter" "session_minutes" {
  name  = "/penny-rdp/session-minutes"
  type  = "String"
  value = tostring(var.session_minutes)
}

resource "aws_ssm_parameter" "ram_limit_gb" {
  name  = "/penny-rdp/ram-limit-gb"
  type  = "String"
  value = tostring(var.ram_limit_gb)
}

resource "aws_ssm_parameter" "auto_rotate" {
  name  = "/penny-rdp/auto-rotate"
  type  = "String"
  value = tostring(var.auto_rotate)
}

resource "aws_ssm_parameter" "rdp_password" {
  name      = "/penny-rdp/rdp-password"
  type      = "SecureString"
  value     = var.rdp_password
  overwrite = true
}

resource "aws_ssm_parameter" "tailscale_authkey" {
  count     = var.tailscale_authkey != "" ? 1 : 0
  name      = "/penny-rdp/tailscale-authkey"
  type      = "SecureString"
  value     = var.tailscale_authkey
  overwrite = true
}

resource "aws_ssm_parameter" "wallpaper_url" {
  count     = var.wallpaper_url != "" ? 1 : 0
  name      = "/penny-rdp/wallpaper-url"
  type      = "String"
  value     = var.wallpaper_url
  overwrite = true
}

# ---------------------------------------------------------------------------
# Security group: RDP reachable ONLY from the operator CIDR.
# Egress stays open for Windows Update, S3, Tailscale and SSM; restrict it
# further with VPC endpoints if your compliance requires it.
# ---------------------------------------------------------------------------
resource "aws_security_group" "rdp" {
  name        = "penny-rdp"
  description = "BWPennyDesk RDP - 3389 only from the operator CIDR"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    description = "RDP from operator only"
    from_port   = 3389
    to_port     = 3389
    protocol    = "tcp"
    cidr_blocks = [var.operator_cidr]
  }

  egress {
    from_port        = 0
    to_port          = 0
    protocol         = "-1"
    cidr_blocks      = ["0.0.0.0/0"]
    ipv6_cidr_blocks = ["::/0"]
  }

  tags = {
    Name = "penny-rdp"
  }
}
