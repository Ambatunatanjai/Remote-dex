# Provision a fresh Windows VM (AWS) — status & activation

## Current status (honest)

**No VM exists yet.** An audit on this date found: repository secrets and
variables are empty, there are no cloud credentials in the environment,
and no self-hosted runner is registered. A Windows VM cannot be conjured
without a cloud account — every provider requires the account owner to
activate an account with a payment method first. That step legally and
technically cannot be automated or skipped, and this project will never
fake it by hosting the session on a GitHub-hosted runner instead.

Everything after that one activation **is automated**: the
`Provision Windows VM (AWS)` workflow creates the VM, installs/configures
Windows, enables RDP, joins Tailscale, creates the RDP account, and
reports measured guest status. The single manual part is account
activation + putting credentials into GitHub Secrets (below).

## One-time activation (the only manual part)

1. **Create/activate an AWS account** at aws.amazon.com (payment method
   required by AWS). New accounts may receive trial credits that offset
   initial usage — check the current pricing/free-trial page; a Windows
   `t3.large` (2 vCPU / 8 GiB) is billed per hour once credits are
   exhausted, including while idle. Use workflow `destroy` when done.
2. **Provide AWS credentials to GitHub Actions** — either:
   - **Option A (simplest): IAM user access key.** Create an IAM user,
     attach a policy allowing it to manage EC2, S3, SSM parameters under
     `/penny-rdp/*`, and the instance IAM role/profile this project
     creates (narrow it to your account/resources; do not reuse a root
     key). Store `AWS_ACCESS_KEY_ID` + `AWS_SECRET_ACCESS_KEY` as
     repository **secrets**.
   - **Option B (recommended): OIDC role.** Add the GitHub OIDC identity
     provider (`token.actions.githubusercontent.com`) to the account,
     create a role trusting `repo:<OWNER>/<REPO>:ref:refs/heads/main`,
     attach an equivalently scoped policy, and set variable
     `AWS_ROLE_ARN`. No long-lived keys then exist.
3. **Set repository configuration:**

   | Kind | Name | Required | Notes |
   |---|---|---|---|
   | Secret | `RDP_PASSWORD` | yes | ≥12 chars, ≥3 character classes. Never printed; stored on the VM only in SSM SecureString. |
   | Secret | `TS_AUTHKEY` | yes if Tailscale on | Tailscale auth key for the VM (docs/SECRETS.md §4). |
   | Secret | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | Option A only | Option B uses `AWS_ROLE_ARN` variable instead. |
   | Variable | `AWS_REGION` | no | Default `us-east-1`. |
   | Variable | `INSTANCE_TYPE` | no | Must be an 8 GiB type; default `t3.large`. |
   | Variable | `TF_STATE_BUCKET` | no | State bucket; auto-created as `penny-rdp-tfstate-<account>` if unset. |
   | Variable | `SESSION_MINUTES` | no | Rotation deadline, default 360. |

## Provision (fully automated after activation)

Run **Provision Windows VM (AWS)** → action `provision`,
`enable_tailscale=true`. The workflow:

1. Verifies credentials exist (fails loudly if not — it never pretends).
2. Auto-creates the Terraform state bucket (versioned/encrypted/private).
3. `terraform apply` creates: EC2 `t3.large` Windows Server 2022 (60 GB
   encrypted gp3), security group with **no inbound rules**, least-privilege
   instance role (SSM core + read own SSM params + scripts bucket),
   SSM parameters (password/auth key as SecureString), scripts bundle in S3.
4. First boot (EC2 user data): installs AWS CLI, reads config/secrets from
   SSM, downloads `scripts/`, runs `setup.ps1` — RAM ≤8 GB asserted,
   RDP account created, NLA on, **Tailscale joined**, Windows Firewall
   allows 3389 only from `100.64.0.0/10`, hourly backup + watcher tasks
   registered, then restores any previous local backup if present.
5. Captures **measured** guest status via SSM (`status.ps1`): real RAM,
   RDP service/listener, Tailscale backend + `100.x` address. The run
   summary prints the connection address only from that measurement;
   if the guest hasn't finished first boot yet it says so and asks you
   to re-run `status` — no address is invented.

First boot typically takes several minutes (AWS CLI install, downloads,
setup, Tailscale join). Re-run action `status` until the summary shows
the measured RAM line and a `100.x` Tailscale address.

## Connect

1. Install Tailscale on your client device and sign in to the **same
   tailnet** the auth key belongs to.
2. RDP client → `<tailscale-ipv4>:3389`, username from the summary
   (default `penny`), password = your `RDP_PASSWORD` secret value.
3. Chrome/OpenCode/etc. are just normal Windows apps on the VM — install
   them in the session as usual. Keep durable files in `C:\PennyData`.

## Lifecycle

- `status` — measured guest status via SSM (RAM, RDP, Tailscale, backup).
- `recreate` — replaces the instance (new disk! copy `C:\PennyData`
  elsewhere first if needed) and replays first-boot setup.
- `destroy` — terminates the VM and Terraform-managed resources
  (state/scripts buckets remain; remove them in AWS console if wanted).
- The VM bills hourly while it exists, idle or not. Destroy it when done.

## Alternative self-hosted path

If you already own a suitable Windows machine, you don't need AWS at
all: register it as the `penny-rdp` self-hosted runner and use the
`Penny RDP (self-hosted)` workflow instead (README quick start). Both
workflows drive the same guest scripts; only the host differs.
