resource "aws_instance" "penny" {
  ami                    = data.aws_ssm_parameter.windows_ami.value
  instance_type          = var.instance_type
  subnet_id              = data.aws_subnets.default.ids[0]
  vpc_security_group_ids = [aws_security_group.rdp.id]
  iam_instance_profile   = aws_iam_instance_profile.instance.name

  # Plain file() content: bootstrap.ps1 contains PowerShell $ variables, so it
  # must NOT go through templatefile(). Nothing secret is interpolated; the
  # guest reads secrets from SSM at boot.
  user_data = "<powershell>\n${file("${path.module}/templates/bootstrap.ps1")}\n</powershell>"

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required" # IMDSv2 only
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = var.root_volume_gb
    encrypted   = true
  }

  tags = {
    Name = "penny-rdp-${var.rdp_username}"
  }

  lifecycle {
    precondition {
      condition     = var.ram_limit_gb == 8 && contains(["t2.large", "t3.large", "t3a.large", "m5.large", "m5d.large", "m6i.large", "m6a.large", "m7i.large"], var.instance_type)
      error_message = "The 8 GB RAM ceiling requires ram_limit_gb=8 and an 8 GiB instance type (default t3.large). Refusing to plan a non-compliant instance."
    }

    precondition {
      condition     = !var.enable_tailscale || var.tailscale_authkey != ""
      error_message = "enable_tailscale=true requires a non-empty tailscale_authkey (GitHub secret TS_AUTHKEY). Set enable_tailscale=false only if you accept console-only access - there is no public RDP path by design."
    }
  }
}
