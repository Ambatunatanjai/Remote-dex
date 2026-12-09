# GitHub configuration: variables & secrets

The workflow uses **OIDC** to talk to AWS, so there are no long-lived AWS keys
anywhere. Repository *variables* hold non-sensitive configuration;
*secrets* hold values that must never be printed.

> Rule enforced throughout this project: **secrets are masked by GitHub in
> logs, and the scripts additionally never echo them.** If you see `***` in a
> log, that is GitHub masking a secret you supplied — by design.

## Repository variables (Settings → Secrets and variables → Actions → Variables)

| Variable | Required | Example | Purpose |
|---|---|---|---|
| `AWS_REGION` | yes | `us-east-1` | Region for the VM, bucket and SSM parameters. |
| `AWS_ROLE_ARN` | yes | `arn:aws:iam::123456789012:role/penny-rdp-deployer` | IAM role the workflow may assume via OIDC. |
| `TF_STATE_BUCKET` | yes | `my-org-tfstate` | Existing S3 bucket holding Terraform state (create it once, block public access, enable versioning + encryption). |
| `TF_STATE_KEY` | no | `penny-rdp/terraform.tfstate` | State key inside that bucket. |
| `OPERATOR_CIDR` | yes* | `203.0.113.4/32` | Your current public IP as CIDR. Only this source can reach RDP. Find yours with e.g. `curl ifconfig.me` and add `/32`. *Can be supplied per-run in the `operator_cidr` dispatch input instead. |
| `INSTANCE_TYPE` | no | `t3.large` | Must be an 8 GiB type (see `infra/terraform/variables.tf`). Default `t3.large`. |
| `SESSION_MINUTES` | no | `360` | Rotation deadline (60–360). Auto-recreate threshold = this − 30 min. |
| `ENABLE_AUTO_RECREATE` | no | `true` | Enables the scheduled (every 30 min) age check that recreates the VM near the deadline. Scheduled GitHub runs are best-effort/delayable — the in-guest watcher is the safety net. |

## Repository secrets (Settings → Secrets and variables → Actions → Secrets)

| Secret | Required | Notes |
|---|---|---|
| `RDP_PASSWORD` | yes for provision/recreate/destroy | ≥12 chars, mix at least 3 of upper/lower/digit/symbol. Stored by Terraform into SSM SecureString `/penny-rdp/rdp-password`; the guest reads it at boot. **It is displayed nowhere**: not in logs, not in the run summary, not in repo files. To connect, use exactly the value you set here. |
| `TS_AUTHKEY` | optional | Tailscale auth key. Stored in SSM SecureString; passed to `tailscale up` via the `TS_AUTHKEY` environment variable, never as a command-line argument. |

## One-time AWS setup

1. **Terraform state bucket** (once):
   ```bash
   aws s3 mb s3://my-org-tfstate --region us-east-1
   aws s3api put-bucket-versioning --bucket my-org-tfstate \
     --versioning-configuration Status=Enabled
   aws s3api put-public-access-block --bucket my-org-tfstate \
     --public-access-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
   ```
2. **OIDC deployer role** trusted only from this repository. Trust policy pattern:

   ```json
   {
     "Version": "2012-10-17",
     "Statement": [{
       "Effect": "Allow",
       "Principal": { "Federated": "arn:aws:iam::<ACCOUNT_ID>:oidc-provider/token.actions.githubusercontent.com" },
       "Action": "sts:AssumeRoleWithWebIdentity",
       "Condition": {
         "StringEquals": {
           "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
           "token.actions.githubusercontent.com:sub": "repo:<OWNER>/<REPO>:ref:refs/heads/main"
         }
       }
     }]
   }
   ```

   Scope `sub` to the branch you actually dispatch from; replace `<ACCOUNT_ID>`, `<OWNER>` and `<REPO>`.

   The role needs permissions for what Terraform manages: EC2 instance/SG/tag
   operations, S3 bucket+object operations on the state bucket and on
   `penny-rdp-backups-<account>` (plus any custom `backup_bucket`), SSM
   `Put/GetParameter` under `/penny-rdp/*`, IAM role/policy/instance-profile
   create+attach for the instance role, `sts:GetCallerIdentity`, and
   `ec2:Describe*`. Review and narrow this policy to your account before
   production use; do not hand the workflow `AdministratorAccess` by habit.

3. Set the variables/secrets above, then dispatch **Penny RDP (provisioned VM) → provision**.

## If you forgot the RDP password

It lives only in SSM SecureString `/penny-rdp/rdp-password` (and in your
secret manager). Read it back deliberately, e.g.:

```bash
aws ssm get-parameter --name /penny-rdp/rdp-password --with-decryption \
  --query Parameter.Value --output text
```

Rotating it = update the `RDP_PASSWORD` secret and run **recreate** (or
`terraform apply`); the new VM reads the new value at boot.
