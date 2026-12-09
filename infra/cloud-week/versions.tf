# The same pins as the main configuration (infra/versions.tf), except Terraform 1.11 or
# newer: its write-only arguments keep the parameters' real values out of the state.
terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}
