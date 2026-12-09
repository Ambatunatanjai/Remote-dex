variable "aws_region" {
  description = "AWS region for the Penny RDP VM and its backup bucket."
  type        = string
  default     = "us-east-1"
}

variable "backup_bucket" {
  description = "Existing S3 bucket for backups + scripts bundle. Empty = create penny-rdp-backups-<account-id>."
  type        = string
  default     = ""
}

variable "instance_type" {
  description = "EC2 instance type. Every allowed type exposes exactly 8 GiB RAM; the plan precondition in instance.tf enforces this."
  type        = string
  default     = "t3.large"

  validation {
    # Every type in this list exposes exactly 8 GiB RAM.
    condition = contains([
      "t2.large", "t3.large", "t3a.large", "m5.large", "m5d.large",
      "m6i.large", "m6a.large", "m7i.large",
    ], var.instance_type)
    error_message = "instance_type must be an 8 GiB type (e.g. t3.large = 2 vCPU / 8 GiB). Larger or smaller types break the 8 GB RAM ceiling."
  }
}

variable "ram_limit_gb" {
  description = "Hard RAM ceiling for the RDP instance, in GB. Must be exactly 8."
  type        = number
  default     = 8

  validation {
    condition     = var.ram_limit_gb == 8
    error_message = "ram_limit_gb must be exactly 8. The ceiling is a project requirement, not a tunable."
  }
}

# NOTE: there is deliberately no operator/public CIDR variable. Port 3389
# is never exposed to the Internet by this deployment: the security group
# has no inbound rules at all, and access is via Tailscale (guest firewall
# allows the 100.64.0.0/10 Tailnet range only, see scripts/access-policy.ps1).

variable "enable_tailscale" {
  description = "Join the VM to Tailscale at first boot (requires tailscale_authkey). Keep true for private RDP access."
  type        = bool
  default     = true
}

variable "rdp_username" {
  description = "Windows username created on the VM."
  type        = string
  default     = "penny"

  validation {
    condition     = can(regex("^[A-Za-z0-9._-]{1,20}$", var.rdp_username))
    error_message = "rdp_username must be 1-20 chars of letters, digits, dot, underscore or hyphen."
  }
}

variable "rdp_password" {
  description = "RDP account password. Supplied to the VM only through SSM SecureString; never commit it."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.rdp_password) >= 12
    error_message = "rdp_password must be at least 12 characters."
  }
}

variable "tailscale_authkey" {
  description = "Optional Tailscale auth key (SSM SecureString). Empty = no Tailscale join."
  type        = string
  sensitive   = true
  default     = ""
}

variable "wallpaper_url" {
  description = "Optional HTTPS wallpaper URL applied on the desktop. Empty = default wallpaper."
  type        = string
  default     = ""
}

variable "session_minutes" {
  description = "Minutes before the in-guest watcher backs up and rotates the session (max 360 = 6 h)."
  type        = number
  default     = 360

  validation {
    condition     = var.session_minutes >= 60 && var.session_minutes <= 360
    error_message = "session_minutes must be between 60 and 360."
  }
}

variable "auto_rotate" {
  description = "Allow the in-guest watcher to reboot the VM at rotation time after a backup."
  type        = bool
  default     = true
}

variable "root_volume_gb" {
  description = "Root EBS volume size in GB (encrypted)."
  type        = number
  default     = 60

  validation {
    condition     = var.root_volume_gb >= 40
    error_message = "root_volume_gb must be at least 40."
  }
}
