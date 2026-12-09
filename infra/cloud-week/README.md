# Cloud week: Terraform

The one EC2 instance that runs ShopOps on k3s for a week. The plan is [docs/cloud-week.md](../../docs/cloud-week.md); the commands for the week are in the [runbook](../../docs/runbook.md#cloud-week). This folder has its own state file, so `terraform destroy` here cannot touch the VPC, the CI role or the budget in `infra/`.

| File | Purpose |
|---|---|
| `versions.tf` | Terraform 1.11 or newer (write-only arguments) and the AWS provider |
| `backend.tf` | State in the existing bucket, key `shopops/cloud-week.tfstate` |
| `providers.tf` | Region and default tags, with `Stack = cloud-week` |
| `variables.tf` | End of the week, instance type (Free plan x86 types only), disk size, versions |
| `base.tf` | Reads the public subnets and the web security group from the main configuration, and picks a subnet whose zone offers the instance type |
| `instance.tf` | The instance: IMDSv2 with one hop, encrypted gp3 disk, no SSH, the user data |
| `user-data.yaml.tftpl` | cloud-init: the settings file and `first-boot.sh`, compressed |
| `first-boot.sh` | The first boot (k3s, add-ons, Argo CD) and the jobs systemd runs later |
| `iam.tf` | The instance's role: Session Manager, its backups, its parameters |
| `backups.tf` | Private S3 bucket for copies of the database dumps, kept 14 days |
| `parameters.tf` | Three SecureString parameters with write-only placeholders |
| `outputs.tf` | Instance ID, public IP, name, bucket, Session Manager command |
| `tests/` | `terraform test` with a mocked AWS provider, and the first-boot script tests |

## Before the first apply

```bash
cd infra/cloud-week
B=$(terraform -chdir=.. output -raw state_bucket)
printf 'state_bucket = "%s"\nweek_ends_at = "2026-12-18T18:00:00+05:00"\n' "$B" > terraform.tfvars
terraform init -backend-config="bucket=$B"
```

Set `week_ends_at` to seven days after the launch. `terraform.tfvars` stays out of Git.

## Plan, read, apply

```bash
terraform plan -out=cloud-week.tfplan
terraform apply cloud-week.tfplan
```

Read the plan before applying it:

- The first apply only creates (`+`).
- `must be replaced` on `aws_instance.k3s` means a new server: the old one and everything on it are gone. That is expected after a change to `first-boot.sh` or the user data, and intended with `-replace`. Otherwise stop.
- The parameters show `value_wo` as write-only: Terraform never stores the real values, and a later apply does not reset them.

## Rebuild and end

- Rebuild the server: `terraform apply -replace=aws_instance.k3s`. The timed recovery is in the runbook.
- End of the week: `terraform destroy`, then the checks in the runbook.

## Tests

```bash
terraform init -backend=false
terraform test
```

The AWS provider is mocked: nothing is created and no account is needed. CI runs these on every pull request, together with ShellCheck and the first-boot script tests.
