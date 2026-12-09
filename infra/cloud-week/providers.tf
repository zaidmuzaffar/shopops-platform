provider "aws" {
  region = var.aws_region

  # The main configuration's tags plus Stack, so the week's resources are easy to find,
  # also when checking that `terraform destroy` left nothing behind.
  default_tags {
    tags = {
      Project   = "shopops"
      ManagedBy = "terraform"
      Ticket    = "PLAT-101"
      Stack     = "cloud-week"
    }
  }
}
