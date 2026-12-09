# Prerequisites

## GitHub side (control plane only — see docs/GITHUB-LIMITS.md)
- Repository variables: `AWS_REGION`, `AWS_ROLE_ARN`, `TF_STATE_BUCKET`,
  `OPERATOR_CIDR` (details: docs/SECRETS.md)
- Repository secret: `RDP_PASSWORD` (optional: `TS_AUTHKEY`)
- No dependency on GitHub-hosted Windows runners or long jobs.

## AWS side (default path)
- IAM OIDC provider for `token.actions.githubusercontent.com`
- A deployer role assumable only from this repo (docs/SECRETS.md)
- An S3 bucket for Terraform state (created once, versioned/encrypted)
- Run permissions for Terraform-managed resources: EC2, S3 (state + backups),
  SSM parameters under `/penny-rdp/*`, IAM role/policy/profile for the instance role

## VM / guest side
- Windows Server 2022 (AMI resolved via SSM `/aws/service/ami-windows-latest/...`)
- Instance with exactly 8 GiB RAM (Terraform enforces an allow-list of types)
- PowerShell 5.1+ (in-box), ability to install the AWS CLI at first boot
- Internet egress for Windows Update, S3, SSM, AWS CLI install (and Tailscale if configured)

## Self-hosted alternative
- Your own Windows host/VM with at most 8 GB total RAM (or an 8 GB VM on a larger host)
- PowerShell 5.1+, admin rights, a backup target that survives the host
  (network share or S3 via AWS CLI)

## Local development
- PowerShell 5.1+ to run `tests/Run-Tests.ps1`
- Terraform >= 1.5 for `infra/terraform` fmt/validate (the workflow pins 1.9.8)
