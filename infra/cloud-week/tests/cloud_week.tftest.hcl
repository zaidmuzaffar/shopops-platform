# Tests for the cloud week configuration. The AWS provider is mocked, so they need no AWS
# account and create nothing. Run in infra/cloud-week:
#   terraform init -backend=false && terraform test
mock_provider "aws" {}

# The main configuration's outputs, as data.terraform_remote_state.base would read them.
override_data {
  target = data.terraform_remote_state.base
  values = {
    outputs = {
      vpc_id             = "vpc-test"
      public_subnet_ids  = ["subnet-a", "subnet-b"]
      security_group_ids = { web = "sg-web", app = "sg-app", db = "sg-db" }
    }
  }
}

# The zones that offer the instance type. They only feed the subnet filter, but the
# provider validates that filter, so it gets real-looking zones instead of an empty list.
override_data {
  target = data.aws_ec2_instance_type_offerings.zones
  values = {
    locations = ["us-east-1a", "us-east-1b"]
  }
}

# Both public subnets are in zones that offer the instance type, unless a run says otherwise.
override_data {
  target = data.aws_subnets.public_offering_type
  values = {
    ids = ["subnet-a", "subnet-b"]
  }
}

variables {
  state_bucket = "test-state"
  week_ends_at = "2026-12-18T13:00:00Z"
}

run "instance_is_locked_down" {
  assert {
    condition     = aws_instance.k3s.instance_type == "m7i-flex.large"
    error_message = "The default instance type must be m7i-flex.large."
  }

  assert {
    condition     = aws_instance.k3s.metadata_options[0].http_tokens == "required"
    error_message = "Only IMDSv2 may answer."
  }

  assert {
    condition     = aws_instance.k3s.metadata_options[0].http_put_response_hop_limit == 1
    error_message = "The hop limit must be 1, so pods cannot reach the instance's credentials."
  }

  assert {
    condition     = aws_instance.k3s.associate_public_ip_address && aws_instance.k3s.subnet_id == "subnet-a"
    error_message = "The instance needs a public IPv4 address in the first public subnet."
  }

  assert {
    condition     = aws_instance.k3s.vpc_security_group_ids == toset(["sg-web"])
    error_message = "Only the web security group (80 and 443) may be attached."
  }

  assert {
    condition     = aws_instance.k3s.root_block_device[0].volume_type == "gp3" && aws_instance.k3s.root_block_device[0].volume_size == 30 && aws_instance.k3s.root_block_device[0].encrypted
    error_message = "The disk must be an encrypted 30 GB gp3 volume."
  }

  assert {
    condition     = aws_instance.k3s.instance_initiated_shutdown_behavior == "stop"
    error_message = "A shutdown from inside must stop the instance, not terminate it."
  }
}

# The user data is decoded as YAML, the way cloud-init reads it, so a broken indentation
# fails here and not on launch day.
run "user_data_carries_settings_not_secrets" {
  assert {
    condition     = startswith(aws_instance.k3s.user_data, "#cloud-config\n")
    error_message = "cloud-init reads the user data as cloud-config only if it starts with #cloud-config."
  }

  assert {
    condition     = yamldecode(aws_instance.k3s.user_data).write_files[0].path == "/etc/shopops/cloud-week.env" && yamldecode(aws_instance.k3s.user_data).write_files[0].permissions == "0600"
    error_message = "The settings must go to /etc/shopops/cloud-week.env, readable by root only."
  }

  assert {
    condition     = strcontains(yamldecode(aws_instance.k3s.user_data).write_files[0].content, "\nWEEK_ENDS_AT=2026-12-18T13:00:00Z\n")
    error_message = "The end of the week must reach the instance."
  }

  assert {
    condition     = strcontains(yamldecode(aws_instance.k3s.user_data).write_files[0].content, "\nHOSTNAME_FQDN=shopops-zaid.duckdns.org\n")
    error_message = "The DuckDNS name must reach the instance."
  }

  assert {
    condition     = strcontains(yamldecode(aws_instance.k3s.user_data).write_files[0].content, "\nPARAM_DUCKDNS_TOKEN=/shopops/cloud-week/duckdns-token\n")
    error_message = "The instance must get the name of the token's parameter, never the token."
  }

  assert {
    condition     = yamldecode(aws_instance.k3s.user_data).write_files[1].content == base64gzip(file("first-boot.sh")) && yamldecode(aws_instance.k3s.user_data).write_files[1].encoding == "gz+b64"
    error_message = "The second file must be first-boot.sh, compressed."
  }

  assert {
    condition     = yamldecode(aws_instance.k3s.user_data).runcmd == [["/usr/local/sbin/shopops-first-boot"]]
    error_message = "cloud-init must run the first-boot script."
  }

  assert {
    condition     = length(aws_instance.k3s.user_data) < 16384
    error_message = "EC2 user data is limited to 16 KB."
  }
}

run "week_end_must_be_a_time" {
  command = plan

  variables {
    week_ends_at = "next friday"
  }

  expect_failures = [var.week_ends_at]
}

run "only_free_plan_x86_types" {
  command = plan

  variables {
    instance_type = "t3.large"
  }

  expect_failures = [var.instance_type]
}

run "subnet_whose_zone_offers_the_type" {
  command = plan

  override_data {
    target = data.aws_subnets.public_offering_type
    values = {
      ids = ["subnet-b"]
    }
  }

  assert {
    condition     = aws_instance.k3s.subnet_id == "subnet-b"
    error_message = "When only the second subnet's zone offers the instance type, the instance must go there."
  }
}

run "no_subnet_offers_the_type" {
  command = plan

  override_data {
    target = data.aws_subnets.public_offering_type
    values = {
      ids = []
    }
  }

  expect_failures = [aws_instance.k3s]
}

run "backups_are_private_and_short_lived" {
  assert {
    condition = alltrue([
      aws_s3_bucket_public_access_block.backups.block_public_acls,
      aws_s3_bucket_public_access_block.backups.block_public_policy,
      aws_s3_bucket_public_access_block.backups.ignore_public_acls,
      aws_s3_bucket_public_access_block.backups.restrict_public_buckets,
    ])
    error_message = "All four public access blocks must be on."
  }

  assert {
    condition     = aws_s3_bucket_lifecycle_configuration.backups.rule[0].filter[0].prefix == "db-backups/" && aws_s3_bucket_lifecycle_configuration.backups.rule[0].expiration[0].days == 14
    error_message = "Copies under db-backups/ must expire after 14 days."
  }

  assert {
    condition     = aws_s3_bucket.backups.force_destroy
    error_message = "destroy must delete the bucket together with its copies."
  }
}

run "instance_role_is_minimal" {
  assert {
    condition = jsondecode(aws_iam_role_policy.instance.policy).Statement == [
      { Sid = "ListBackups", Effect = "Allow", Action = "s3:ListBucket", Resource = aws_s3_bucket.backups.arn },
      { Sid = "ReadWriteBackups", Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject"], Resource = "${aws_s3_bucket.backups.arn}/db-backups/*" },
      { Sid = "ReadParameters", Effect = "Allow", Action = "ssm:GetParameter", Resource = [aws_ssm_parameter.sealing_crt.arn, aws_ssm_parameter.sealing_key.arn, aws_ssm_parameter.duckdns_token.arn] },
      { Sid = "SaveSealingKey", Effect = "Allow", Action = "ssm:PutParameter", Resource = [aws_ssm_parameter.sealing_crt.arn, aws_ssm_parameter.sealing_key.arn] },
    ]
    error_message = "The inline policy must allow exactly this: list the bucket, read and write db-backups/, read the three parameters, write the two sealing-key parameters."
  }

  assert {
    condition     = aws_iam_role_policy_attachment.session_manager.policy_arn == "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
    error_message = "The only managed policy is AWS's Session Manager policy."
  }
}

run "parameters_are_secure_strings" {
  assert {
    condition = [aws_ssm_parameter.sealing_crt.name, aws_ssm_parameter.sealing_key.name, aws_ssm_parameter.duckdns_token.name] == [
      "/shopops/cloud-week/sealing-key/tls.crt",
      "/shopops/cloud-week/sealing-key/tls.key",
      "/shopops/cloud-week/duckdns-token",
    ]
    error_message = "The parameter names are fixed: the launch-day commands and the runbook use them."
  }

  assert {
    condition     = toset([aws_ssm_parameter.sealing_crt.type, aws_ssm_parameter.sealing_key.type, aws_ssm_parameter.duckdns_token.type]) == toset(["SecureString"])
    error_message = "All three parameters must be SecureString."
  }
}
