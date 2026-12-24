# Cost report (December 2026)

| | |
|---|---|
| **Date** | 7 December 2026 |
| **Scope** | Everything ShopOps uses: the laptop cluster, GitHub, Slack and the AWS account |
| **Bottom line** | Nothing has been paid. AWS used $5.30 of Free Tier credits since September, almost all of it on disks nobody was using |
| **Biggest find** | Three stopped EC2 instances from a course before ShopOps kept 24 GB of disks alive in eu-north-1 for about $2 a month. They were deleted on 7 December |
| **Deadline** | The AWS Free plan ends about 20 March 2027; the cloud week must happen before that |

Prices are AWS list prices for us-east-1 (on-demand, Linux), checked on 7 December 2026. Times are Pakistan time (UTC+5).

## Why

A platform team should know what each part of the system costs, what keeps it at that number, and what the next step will cost before taking it. This report answers those three questions for ShopOps, and records how a small leak was found with nothing but the billing pages and a read-only scan.

## What ShopOps costs today

| Part | Where it runs | Cost, 1–7 December | Why |
|---|---|---|---|
| App, database, monitoring, Argo CD | k3d on the laptop | $0 | No cloud compute at all |
| CI and container images | GitHub Actions and GHCR | $0.33 at list price, **$0 billed** | Standard runners are free for public repositories, and so are public packages |
| Alerts | Slack | $0 | Free plan |
| Terraform resources | AWS: VPC, subnets, security groups, S3 state bucket, GitHub OIDC role, budget | **$0 billed** | Free Tier credits; the project's own resources cost a few cents at most |

### The AWS bill

| Month | Usage before credits | Invoice |
|---|---|---|
| September (from the 20th) and October | $2.90 | $0.00 |
| November | $2.01 | $0.00 |
| December, 1–7 | $0.39 (the forecast of $2.07 was made before the cleanup) | $0.00 |
| **Total** | **$5.30** | **$0.00** |

| Credit | Amount | Used |
|---|---|---|
| AWS Free Tier (sign-up) | $100 | $4.91 |
| Explore AWS: launch an instance using EC2 | $20 | $0 |
| Explore AWS: set up a cost budget using AWS Budgets | $20 | $0 |
| **Total** | **$140** | **$5.30 estimated, $134.70 left** |

The bill's charges by service list four services, all at $0.00 after credits: EC2, data transfer, S3 and Glue. The budget status was OK, and the cost anomaly monitor had found nothing.

## Where the money went

The invoice said $0.00 every month, so the only way to see the spend was to look at usage before credits.

1. **Billing home:** about $2 a month before credits, steady since September. ShopOps' Terraform started in November and creates no EC2 at all, so the cost was older than the project.
2. **Cost breakdown by service:** almost all of it was "EC2 - Other", the bucket for things around EC2 such as disks, snapshots and NAT gateways.
3. **Cost Explorer**, filtered to service `EC2-Other` and grouped by usage type: only one line continued after September, `EUN1-EBS:VolumeUsage.gp3`. `EUN1` is eu-north-1 (Stockholm) and `EBS:VolumeUsage.gp3` is gp3 disk storage. Cost Explorer showed $0.00 next to each line because it includes the credits; the names were what mattered.
4. **A read-only scan of every region** (the commands are under [Checking it again](#checking-it-again)): eu-north-1 held three stopped `t3.micro` instances, each with an 8 GB gp3 disk, all created on 20 September, the account's first day, for a course lab. Every other region was empty: no other instances, disks, snapshots, images or Elastic IPs.
5. **The numbers match:** 3 × 8 GB = 24 GB of gp3 at about $0.08 per GB-month is about $2 a month, the same as November's $2.01. Since September these disks used almost all of the $5.30.

A stopped instance costs nothing for compute, but its disk is billed every hour it exists. The three instances were terminated on 7 December at about 15:45, after a check that termination protection was off and that each disk was set to be deleted with its instance. Right afterwards all three showed `terminated` and eu-north-1 had no disks left. What remains is the Terraform state bucket, which costs cents.

## What keeps it free

- **A budget that counts usage before credits.** [`infra/budgets.tf`](../infra/budgets.tf) e-mails at $1 and $5 of actual spend and when the month's forecast passes $20. It sets `include_credit = false`, so it reacts to waste even while the invoice is $0.00. Budgets that only send alerts are free; AWS limits only budgets with actions (two free).
- **A cost anomaly monitor**, active, with nothing detected so far.
- **No billable compute in Terraform.** It never creates EC2, NAT gateways, load balancers, EKS, RDS or Elastic IPs ([infra/README](../infra/README.md)). The Terraform state uses S3's own locking, so there is no DynamoDB table either.
- **The cluster runs on the laptop.** Everything that would cost money in the cloud (nodes, a load balancer, a database) runs in k3d.
- **The Free plan itself.** Nothing can be charged until the account is upgraded to the Paid plan, and ShopOps never upgrades it.

## The deadline: about 20 March 2027

The Free plan ends six months after the account was opened, or earlier if the credits run out. This account was opened on 20 September 2026, so the plan ends about 20 March 2027. The account then closes automatically. AWS keeps its content for 90 days in case it is upgraded to the Paid plan, and deletes everything after that.

The Credits page shows 20 September 2027 as the expiry date, but that date only matters after an upgrade to the Paid plan: credits last 12 months from sign-up only on a Paid account.

So the cloud week, and the `terraform destroy` at its end, have to happen before March. `terraform destroy` removes everything except the state bucket, which is protected on purpose (`prevent_destroy`); it costs cents, and it goes when the account closes.

## The cloud week: what it will cost

> **Update, 24 December:** the week ran from 15 to 22 December and came to about $17.50, calculated from the hours used ([results](cloud-week.md#cost)). Everything it created has been removed. The estimate below is unchanged.

The plan: for one week, run the same chart with Argo CD and the monitoring stack on k3s on one EC2 instance in us-east-1, then destroy everything.

New accounts on the Free plan can use these instance types: `t3.micro`, `t3.small`, `t4g.micro`, `t4g.small`, `c7i-flex.large` and `m7i-flex.large`. The micro and small types (1–2 GB) are too small for Argo CD and kube-prometheus-stack on top of the app, and `c7i-flex.large` has 4 GB, so the choice is `m7i-flex.large` (2 vCPUs, 8 GB).

| Item | Amount | Price | 7 days (168 hours) |
|---|---|---|---|
| `m7i-flex.large` | 1 instance | $0.0958 per hour | $16.09 |
| Public IPv4 address | 1 | $0.005 per hour | $0.84 |
| EBS gp3 root disk | 30 GB | $0.08 per GB-month | $0.55 |
| S3 copies of the backups | a few MB | $0.023 per GB-month | under $0.01 |
| **Total** | | | **about $17.50, from the credits** |

For comparison, a `t4g.small` (2 GB) week would be about $4.21, but it would not fit the stack.

What to expect during the week:

- The budget's $1 and $5 alerts will fire, because they count usage before credits. That is the budget doing its job, not a problem.
- About $117 of credits will be left afterwards.
- At the end: `terraform destroy`, then the scan below, to prove that no instance, disk or address is left in any region.

## What a company would pay for the same platform

The same pieces as managed AWS services, for one month (730 hours), at list price:

| Piece | Typical company setup | Per month | ShopOps today |
|---|---|---|---|
| Kubernetes control plane | EKS, 1 cluster ($0.10 per hour) | $73.00 | k3s in k3d on the laptop |
| Worker nodes | 2 × `m7i-flex.large` | $139.87 | The laptop |
| Database | RDS PostgreSQL `db.t4g.micro`, one zone ($0.016 per hour) | $11.68 + storage | PostgreSQL StatefulSet |
| Load balancer | Application Load Balancer ($0.0225 per hour) | $16.43 + traffic | Traefik in the cluster |
| Internet access from private subnets | NAT gateway, one zone ($0.045 per hour) | $32.85 + $0.045 per GB | Not needed |
| Public IPv4 addresses | Load balancer (2) and NAT gateway (1) | $10.95 | None |
| **Total** | | **about $285 before traffic and storage** | **$0** |

A company pays this for good reasons: a control plane it does not have to run, database backups and failover, a load balancer across zones. ShopOps gives those up because it is a learning project on one laptop. The cloud week is the step in between.

## Lessons

- **Stopped is not free.** A stopped instance's disk is billed every hour.
- **Look in every region.** ShopOps uses us-east-1; the leftovers were in eu-north-1, where nobody had looked for two months.
- **Credits hide waste.** The invoice said $0.00 every month. Usage before credits is what shows the spend, which is why the budget counts it.
- **The bill and the inventory should agree.** 24 GB of disks explained November's $2.01; when the two disagree, something is still hiding.

## Checking it again

Every region, read-only (it takes about a minute):

```bash
export AWS_PAGER=""
for r in $(aws ec2 describe-regions --query 'Regions[].RegionName' --output text); do
  echo "== $r"
  aws ec2 describe-instances --region "$r" --query 'Reservations[].Instances[].[InstanceId,State.Name,InstanceType]' --output text
  aws ec2 describe-volumes --region "$r" --query 'Volumes[].[VolumeId,State,Size,VolumeType,CreateTime]' --output text
  aws ec2 describe-snapshots --region "$r" --owner-ids self --query 'Snapshots[].[SnapshotId,VolumeSize,StartTime]' --output text
  aws ec2 describe-images --region "$r" --owners self --query 'Images[].[ImageId,Name,CreationDate]' --output text
  aws ec2 describe-addresses --region "$r" --query 'Addresses[].[PublicIp,InstanceId]' --output text
done
```

An empty region prints only its `== name` line.

In the console (Billing and Cost Management):

- **Home:** the month's cost before credits and the forecast.
- **Credits:** what is left.
- **Cost Explorer:** filter on a service, group by usage type. The region is the prefix of each usage type (none for us-east-1). With credits included every line shows $0.00; to see the amounts, exclude the `Credit` charge type.

Looking is free in the console. Cost Explorer's API is charged per request, so these checks do not use it.

## Sources

Prices and rules as published on 7 December 2026:

- [AWS Free Tier plans](https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/free-tier-plans.html) and [Free Tier FAQs](https://aws.amazon.com/free/faqs/)
- [EC2 instance types eligible for the Free Tier](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-free-tier-usage.html) and [EC2 on-demand prices](https://aws.amazon.com/ec2/pricing/on-demand/)
- [VPC pricing](https://aws.amazon.com/vpc/pricing/) (public IPv4 addresses, NAT gateway)
- [EBS pricing](https://aws.amazon.com/ebs/pricing/) and [S3 pricing](https://aws.amazon.com/s3/pricing/)
- [Elastic Load Balancing pricing](https://aws.amazon.com/elasticloadbalancing/pricing/), [EKS pricing](https://aws.amazon.com/eks/pricing/) and [RDS for PostgreSQL pricing](https://aws.amazon.com/rds/postgresql/pricing/)
- [AWS Budgets pricing](https://aws.amazon.com/aws-cost-management/aws-budgets/pricing/)
- GitHub billing for [Actions](https://docs.github.com/en/billing/concepts/product-billing/github-actions) and [Packages](https://docs.github.com/en/billing/concepts/product-billing/github-packages)
