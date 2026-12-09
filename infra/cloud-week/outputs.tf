output "instance_id" {
  description = "The k3s instance. Session Manager connects to it by this ID."
  value       = aws_instance.k3s.id
}

output "public_ip" {
  description = "The instance's public IPv4 address. It changes when the instance is rebuilt, or stopped and started; DuckDNS follows it."
  value       = aws_instance.k3s.public_ip
}

output "hostname" {
  description = "The shop's DuckDNS name."
  value       = var.hostname
}

output "backup_bucket" {
  description = "The S3 bucket with the copies of the database dumps."
  value       = aws_s3_bucket.backups.bucket
}

output "session_command" {
  description = "Opens a shell on the instance (Session Manager, no SSH)."
  value       = "aws ssm start-session --target ${aws_instance.k3s.id} --region ${var.aws_region}"
}
