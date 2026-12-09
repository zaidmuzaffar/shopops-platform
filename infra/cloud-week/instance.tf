# Ubuntu 24.04 LTS for x86, from Canonical's public parameter. ignore_changes keeps a newer
# image from replacing the running instance; a rebuild with -replace takes the newest one.
data "aws_ssm_parameter" "ubuntu" {
  name = "/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
}

locals {
  # Written to /etc/shopops/cloud-week.env for first-boot.sh. Names and versions only: the
  # DuckDNS token and the sealing key stay in Parameter Store.
  settings = {
    HOSTNAME_FQDN                = var.hostname
    WEEK_ENDS_AT                 = var.week_ends_at
    AWS_REGION                   = var.aws_region
    BACKUP_BUCKET                = aws_s3_bucket.backups.bucket
    PARAM_SEALING_CRT            = aws_ssm_parameter.sealing_crt.name
    PARAM_SEALING_KEY            = aws_ssm_parameter.sealing_key.name
    PARAM_DUCKDNS_TOKEN          = aws_ssm_parameter.duckdns_token.name
    REPO_URL                     = var.repo_url
    K3S_VERSION                  = var.versions.k3s
    HELM_VERSION                 = var.versions.helm
    SEALED_SECRETS_CHART_VERSION = var.versions.sealed_secrets_chart
    CERT_MANAGER_VERSION         = var.versions.cert_manager
    KPS_CHART_VERSION            = var.versions.kube_prometheus_stack
    ARGOCD_VERSION               = var.versions.argocd
  }

  # One NAME=value line per setting. The template indents them with indent(); a for loop
  # in the template would need "~}", which also strips the next line's indentation.
  # first-boot.sh is compressed, so the user data stays far below EC2's 16 KB limit.
  user_data = templatefile("${path.module}/user-data.yaml.tftpl", {
    env_file          = join("\n", [for name, value in local.settings : "${name}=${value}"])
    first_boot_gz_b64 = base64gzip(file("${path.module}/first-boot.sh"))
  })
}

# No key pair and no port 22 (CI checks both): the shell is Session Manager.
resource "aws_instance" "k3s" {
  ami                                  = data.aws_ssm_parameter.ubuntu.insecure_value
  instance_type                        = var.instance_type
  subnet_id                            = local.subnet_id
  vpc_security_group_ids               = [local.security_group_id]
  associate_public_ip_address          = true
  iam_instance_profile                 = aws_iam_instance_profile.instance.name
  instance_initiated_shutdown_behavior = "stop"

  # User data runs only on a new instance, so a change to it (first-boot.sh included)
  # replaces the instance on the next apply.
  user_data                   = local.user_data
  user_data_replace_on_change = true

  # IMDSv2 only, with one hop: processes on the host get the role's credentials, pods on
  # the cluster network do not.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_gb
    encrypted             = true
    delete_on_termination = true
  }

  tags = {
    Name = "shopops-cloud-week"
  }

  lifecycle {
    ignore_changes = [ami]

    precondition {
      condition     = local.subnet_id != null
      error_message = "Neither public subnet is in an Availability Zone that offers ${var.instance_type}. Try c7i-flex.large."
    }
  }
}
