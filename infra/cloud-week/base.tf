# The network comes from the main configuration (infra/). Its state is only read here.
data "terraform_remote_state" "base" {
  backend = "s3"

  config = {
    bucket = var.state_bucket
    key    = "shopops/terraform.tfstate"
    region = var.aws_region
  }
}

# Not every Availability Zone offers every instance type, and the main configuration put
# its two public subnets in the account's first two zones. The instance goes into the
# first of those subnets whose zone offers var.instance_type.
data "aws_ec2_instance_type_offerings" "zones" {
  location_type = "availability-zone"

  filter {
    name   = "instance-type"
    values = [var.instance_type]
  }
}

data "aws_subnets" "public_offering_type" {
  filter {
    name   = "subnet-id"
    values = data.terraform_remote_state.base.outputs.public_subnet_ids
  }

  filter {
    name   = "availability-zone"
    values = data.aws_ec2_instance_type_offerings.zones.locations
  }
}

locals {
  usable_subnet_ids = [
    for id in data.terraform_remote_state.base.outputs.public_subnet_ids : id
    if contains(data.aws_subnets.public_offering_type.ids, id)
  ]

  # null when no subnet fits: the instance's precondition then says so.
  subnet_id = try(local.usable_subnet_ids[0], null)

  # The web security group: 80 and 443 from the internet, nothing else.
  security_group_id = data.terraform_remote_state.base.outputs.security_group_ids["web"]
}
