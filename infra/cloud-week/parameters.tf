# The secrets the instance needs, created with the placeholder "unset". The real values are
# written outside Terraform: the DuckDNS token by hand on launch day, the sealing key by
# the first boot. Write-only arguments keep them out of the plan and the state, and a later
# apply does not reset them. The sealing key is two parameters because a standard
# parameter holds at most 4 KB. `terraform destroy` deletes all three.
resource "aws_ssm_parameter" "sealing_crt" {
  name             = "/shopops/cloud-week/sealing-key/tls.crt"
  type             = "SecureString"
  value_wo         = "unset"
  value_wo_version = 1
}

resource "aws_ssm_parameter" "sealing_key" {
  name             = "/shopops/cloud-week/sealing-key/tls.key"
  type             = "SecureString"
  value_wo         = "unset"
  value_wo_version = 1
}

resource "aws_ssm_parameter" "duckdns_token" {
  name             = "/shopops/cloud-week/duckdns-token"
  type             = "SecureString"
  value_wo         = "unset"
  value_wo_version = 1
}
