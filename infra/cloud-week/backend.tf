# Its own state file in the existing state bucket, so `terraform destroy` here cannot touch
# the VPC, the CI role or the budget. The bucket name is passed at init time (README.md):
#   terraform init -backend-config="bucket=$(terraform -chdir=.. output -raw state_bucket)"
terraform {
  backend "s3" {
    key          = "shopops/cloud-week.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}
