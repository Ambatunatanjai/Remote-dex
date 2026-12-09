output "instance_id" {
  description = "EC2 instance id of the Penny RDP VM."
  value       = aws_instance.penny.id
}

output "public_ip" {
  description = "Public IPv4 used for the RDP connection."
  value       = aws_instance.penny.public_ip
}

output "private_ip" {
  description = "Private IPv4 inside the VPC (also used with Tailscale/Direct Connect)."
  value       = aws_instance.penny.private_ip
}

output "rdp_port" {
  description = "RDP port (always 3389)."
  value       = 3389
}

output "rdp_username" {
  description = "Windows username for RDP."
  value       = var.rdp_username
}

output "instance_type" {
  description = "Instance type (8 GiB RAM types only)."
  value       = aws_instance.penny.instance_type
}

output "ram_limit_gb" {
  description = "Enforced RAM ceiling in GB."
  value       = var.ram_limit_gb
}

output "backup_bucket" {
  description = "S3 bucket holding backups and the scripts bundle. Survives instance replacement."
  value       = aws_s3_bucket.backups.id
}

output "session_minutes" {
  description = "Minutes before in-guest backup + rotation triggers."
  value       = var.session_minutes
}

output "password_parameter" {
  description = "SSM SecureString holding the RDP password (value is never an output; read it in the AWS console/CLI if you forgot it)."
  value       = aws_ssm_parameter.rdp_password.name
}
