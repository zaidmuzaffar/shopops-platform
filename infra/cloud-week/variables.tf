variable "aws_region" {
  description = "AWS region, the same as the main configuration's."
  type        = string
  default     = "us-east-1"
}

variable "state_bucket" {
  description = "The Terraform state bucket (terraform -chdir=.. output -raw state_bucket). The main configuration's outputs are read from it."
  type        = string
}

variable "week_ends_at" {
  description = "When the week ends: an RFC 3339 time with its zone, such as 2026-12-18T18:00:00+05:00. The instance stops itself then."
  type        = string

  # No check that it lies in the future: `terraform destroy` after the week must still pass.
  validation {
    condition     = can(formatdate("YYYY", var.week_ends_at))
    error_message = "week_ends_at must be an RFC 3339 time with its zone, such as 2026-12-18T18:00:00+05:00."
  }
}

variable "hostname" {
  description = "The DuckDNS name. The instance points it at its own public IP on every boot."
  type        = string
  default     = "shopops-zaid.duckdns.org"
}

variable "instance_type" {
  description = "EC2 instance type. Only the x86 types that the AWS Free plan includes are allowed."
  type        = string
  default     = "m7i-flex.large"

  validation {
    condition     = contains(["m7i-flex.large", "c7i-flex.large", "t3.small", "t3.micro"], var.instance_type)
    error_message = "instance_type must be one of the Free plan's x86 types: m7i-flex.large, c7i-flex.large, t3.small or t3.micro."
  }
}

variable "root_volume_gb" {
  description = "Size of the encrypted gp3 disk, in GB."
  type        = number
  default     = 30
}

variable "repo_url" {
  description = "The ShopOps repository. The first boot clones main from it."
  type        = string
  default     = "https://github.com/zaidmuzaffar/shopops-platform.git"
}

variable "versions" {
  description = "The versions the laptop runs (docs/cloud-week.md). The first boot installs exactly these."
  type = object({
    k3s                   = string
    helm                  = string
    sealed_secrets_chart  = string
    cert_manager          = string
    kube_prometheus_stack = string
    argocd                = string
  })
  default = {
    k3s                   = "v1.36.4+k3s1"
    helm                  = "v4.3.1"
    sealed_secrets_chart  = "2.22.0"
    cert_manager          = "v1.21.3"
    kube_prometheus_stack = "93.3.1"
    argocd                = "v3.6.1"
  }
}
