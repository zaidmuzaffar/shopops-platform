# Cloud week

> **Status:** done. The week ran from 15 to 22 December 2026 and everything it created has been removed; the [results](#results) are at the end. The plan above them is kept as written on 9 December.

| | |
|---|---|
| **What** | ShopOps runs for 7 days on AWS: k3s on one EC2 instance, deployed by Argo CD from Git |
| **Why** | To show, with measured numbers, that the platform runs on real cloud infrastructure, comes back after losing its server, and can be removed without leftovers |
| **Budget** | About $17.50 of AWS Free plan credits ([cost report](cost-report.md#the-cloud-week-what-it-will-cost)) |
| **Deadline** | Before the AWS Free plan ends, about 20 March 2027 |

## Why

Until now ShopOps has only run on a laptop. The [architecture document](architecture.md#the-cloud-week) and the [cost report](cost-report.md) end with one planned step: run the same platform in the cloud for a week, then destroy it. This document is the plan for that week. Nobody needs the shop to be online; what has to come out of the week is evidence: numbers that can be checked, written up in this document, the README and the case study.

## Goals

1. Run the same chart, Argo CD and monitoring stack on AWS for 7 days, with the images CI pushes to GHCR, HTTPS with a trusted certificate, alerts in Slack and daily backups copied to S3.
2. Measure four things: how long the platform takes to come back after losing its server, how often it was up, how fast it answers over the internet, and what the week cost.
3. Remove everything with `terraform destroy` and prove with a scan that nothing is left.
4. Write down the results, including everything that went wrong.

## Non-goals

- High availability. One instance is a single point of failure, and that is accepted for a week.
- Real users or real data.
- Anything from the company version in the cost report: EKS, RDS, a load balancer, a NAT gateway, Elastic IPs, a paid domain.

## What would make it a failure, even if the shop works

- Anything still running or billed after the week.
- A secret in Git, in a log, in a screenshot, in the instance's user data or in the Terraform state.
- An upgrade of the AWS account to the Paid plan.
- A recovery time that hides manual work. Every manual step is counted and listed next to the number.

## Constraints

- **AWS Free plan.** Only the instance types it allows; `m7i-flex.large` (2 vCPUs, 8 GB) is the only one big enough for Argo CD and the monitoring stack on top of the app. About $134 of credits are left.
- **No way in except HTTP and HTTPS.** The instance uses the `web` security group that Terraform already has. There is no SSH and no key pair.
- **The laptop cluster keeps running.** Both clusters follow the same `main` branch and post to the same Slack channel.
- **CI can only read AWS.** Its role plans but never applies, so every `apply` and `destroy` runs from the laptop, as before.

## Options considered

### How the cluster is built

| Option | For | Against |
|---|---|---|
| **Terraform creates the instance; on first boot the instance installs k3s and the add-ons and hands the app to Argo CD** (chosen) | The whole platform comes back from Git with one command, so the recovery time can be measured | The first-boot script has to be right; mistakes show up only on a real instance |
| Terraform creates the instance; the rest is typed by hand over Session Manager | Every step is visible and easy to debug | Losing the server means an hour of typing, so a recovery time means nothing |
| EKS, RDS and a load balancer | What a company would run | About $285 a month, and against the project's rules |

### Name and HTTPS

| Option | For | Against |
|---|---|---|
| A name made from the IP address, such as `1-2-3-4.sslip.io` | No sign-up | sslip.io is not on the [Public Suffix List](https://publicsuffix.org/list/), so Let's Encrypt counts every sslip.io certificate in the world against one limit of 50 a week; the name also changes with the IP |
| A Let's Encrypt certificate for the bare IP address | No name needed | The address looks like `https://1.2.3.4`, changes when the server is rebuilt, and needs six-day certificates |
| **A free DuckDNS name, such as `<name>.duckdns.org`** (chosen) | `duckdns.org` is on the Public Suffix List, so the name has its own Let's Encrypt limits; the name stays the same when the server is rebuilt | Needs a free DuckDNS account and a token, which is one more secret |

## Design

### Infrastructure: `infra/cloud-week/`

A separate Terraform configuration with its own state file (`shopops/cloud-week.tfstate` in the existing state bucket). The end of the week is `terraform destroy` in this folder, and it cannot touch the VPC, the CI role or the budget. It reads the VPC, the public subnet and the `web` security group from the outputs of the main configuration.

| Resource | Details |
|---|---|
| EC2 instance | `m7i-flex.large`, Ubuntu 24.04 LTS, public subnet with a public IPv4 address, `web` security group only, encrypted 30 GB gp3 disk, IMDSv2 only with a hop limit of 1, so pods on the cluster network cannot reach the instance's credentials |
| IAM role for the instance | Session Manager; read and write in its own S3 prefix; read the three parameters and write only the two that hold the sealing key; nothing else. AWS's Session Manager policy also allows reading other parameters in the account, so none are kept there during the week |
| S3 bucket for backups | Private, encrypted, copies expire after 14 days; `terraform destroy` deletes it with its contents |
| Three SecureString parameters | `/shopops/cloud-week/sealing-key/tls.crt` and `/shopops/cloud-week/sealing-key/tls.key` (the key is split in two because a standard parameter holds at most 4 KB), and `/shopops/cloud-week/duckdns-token`. Terraform creates them with a write-only placeholder (Terraform 1.11 or newer), so their real values never enter the state; `destroy` deletes them |
| Variable `week_ends_at` | The date and time the week ends; it has no default, so it is always set on purpose |

### First boot

The instance's user data holds the settings and the script `infra/cloud-week/first-boot.sh`, compressed to stay under EC2's 16 KB limit. It contains no secrets: the script reads them from Parameter Store. In order:

1. Set a timer that shuts the instance down at `week_ends_at`. A shutdown from inside stops the instance, so compute billing ends even if the week is forgotten.
2. Point the DuckDNS name at the instance's public IP.
3. Install k3s (pinned version) and Helm.
4. Restore the Sealed Secrets key from its two parameters if one is saved there; on the very first boot, let the controller create a key and save it to them.
5. Install Sealed Secrets, cert-manager, kube-prometheus-stack and Argo CD, all pinned to the versions the laptop runs.
6. Create the Argo CD application `shopops-cloud`, which follows `main` with `values.yaml` and `values-cloud.yaml`.
7. Start a timer that copies new backup files to S3 every hour.

### Secrets

The cloud cluster gets its own Sealed Secrets key; the laptop's key never leaves the laptop. After the first boot, the database password (a new one) and the Slack webhook URL are sealed for the cloud key and committed to `values-cloud.yaml`. The saved key means a rebuilt server opens the same sealed values, so a rebuild needs no new commit. The Let's Encrypt account is created without an email address.

### The app

- `k8s/helm/shopops/values-cloud.yaml`: GHCR images pinned to the commit SHA CI built (never `latest`), the DuckDNS name, a Let's Encrypt issuer instead of the local CA, replica counts and memory sized for one 8 GB node.
- A new chart template for the Let's Encrypt issuer (staging first, then production, so failed tries do not use up the real limits).
- Every Slack message says which cluster sent it, for example `[cloud] FIRING: ShopOpsApiUnavailable`.

### Access

No SSH. A shell on the instance comes from AWS Session Manager. Argo CD and Grafana stay private and are opened through Session Manager port forwarding; only the shop is public.

### Backups

The daily backup job runs unchanged in the cluster. The instance itself copies the dump files to S3, so no pod holds AWS credentials. To restore after losing the server, the files are copied back from S3 and the existing restore job from the [runbook](runbook.md) runs.

## What gets measured

| Measurement | How | Recorded as |
|---|---|---|
| Setup time | From `terraform apply` until the shop answers over HTTPS | Minutes, and each manual step |
| Recovery after losing the server | On day 3 or 4: `terraform apply -replace` on the instance, then the restore from S3, until the old products are back | Minutes, and each manual step |
| Uptime | A GitHub Actions workflow requests `/readyz` over HTTPS every 15 minutes; that path goes through Nginx and the API to the database | Checks passed out of checks run |
| Speed over the internet | The existing k6 load test, run from the laptop against the public address | Requests, error rate, p95 |
| Cost | Cost Explorer every day; the invoice after the month closes | Dollars, against the $17.50 estimate |
| Leftovers | The region scan from the cost report, after `destroy` | Instances, disks and addresses left: should be 0 |

## Steps

1. This plan.
2. `infra/cloud-week/` and the first-boot script. Nothing is created yet.
3. The app changes: `values-cloud.yaml`, the Let's Encrypt issuer, the cluster name in Slack, the `shopops-cloud` application.
4. The uptime workflow. It does nothing until the repository variable `SHOP_URL` is set.
5. Launch: create the DuckDNS name and save its token in Parameter Store, `terraform apply`, seal the two secrets for the cloud key, switch from the staging certificate to the real one, set `SHOP_URL`. Day 1 starts.
6. Day 3 or 4: lose the server and bring it back, timed. Run the load test.
7. Day 7: the instance stops itself. `terraform destroy`, the region scan, the final numbers in this document, then the README, the case study and the CV.

## Risks

| Risk | What happens |
|---|---|
| The week is forgotten | The instance stops itself at `week_ends_at`; the budget alerts at $1, $5 and $20 still fire |
| Let's Encrypt refuses or limits | Staging first; the name never changes, so a rebuild counts as a renewal |
| The first boot fails halfway | Its log is read over Session Manager, the script is fixed in Git, and `terraform apply -replace` starts again |
| Memory runs out on one node | Replicas and limits are sized for 8 GB and watched in Grafana |
| DuckDNS is down | The uptime checks fail and are recorded as they are |

## After the week

- `terraform destroy` in `infra/cloud-week/`, then the region scan and a check that the three parameters are gone.
- Point the DuckDNS name away, then remove `SHOP_URL`.
- The main configuration (VPC, CI role, budget) costs nothing and stays until it is removed before the Free plan ends.

## Results

Times are UTC.

| Measurement | Result |
|---|---|
| Setup time | 47 min, nearly all of it one-time work by hand; the first boot itself took 3 min 28 s |
| Recovery after losing the server | 12 min 55 s until the old products were back; the shop answered over HTTPS after 6 min 23 s |
| Speed over the internet | 5,375 requests, none failed, p95 255 ms, of which about 218 ms is the distance |
| Uptime | 29 of 29 checks passed, but GitHub ran only about 4% of the planned checks, so this is not an uptime percentage |
| Cost | About $17.50 of credits, calculated from the hours used at list price; still to be checked against the invoice in January |
| Leftovers | 0 instances, disks and addresses from the cloud week |

### Setup, 15 December

| Time | Step | By hand |
|---|---|---|
| 05:29:42 | `terraform apply`: the instance starts (T0) | The plan read, then `yes` |
| 05:30:02 | The first boot starts: k3s, Sealed Secrets, cert-manager, monitoring and Argo CD, then the app is handed to Argo CD | No |
| | The DuckDNS token is saved in Parameter Store | Typed at a hidden prompt |
| 05:33:30 | The first boot is done, after 3 min 28 s | |
| 06:00:41 | The database password and the Slack webhook are sealed for the cloud's key; [#27](https://github.com/zaidmuzaffar/shopops-platform/pull/27) merged at 06:02:18 | Yes |
| 06:10:02 | The staging certificate is ready: switch to the real one, [#28](https://github.com/zaidmuzaffar/shopops-platform/pull/28) merged at 06:11:28, then the staging certificate deleted | Yes |
| 06:16:49 | `/readyz` answers over HTTPS with a trusted certificate (T_ready) | |
| about 06:27 | The uptime check is on, and its first run is green | Yes |

Setup took **47 min 07 s**. The machine's part was quick; the rest was one-time work that a rebuild does not repeat, because the secrets can only be sealed once the first boot has made the key, and the real certificate waits for the staging one. The 27 minutes between the end of the first boot and the sealed secrets were also the first time in a Session Manager shell: which command runs on the Mac and which on the instance.

### Recovery after losing the server, 19 December

Before the drill a product, `Test after backup`, was added after that day's 08:00 backup, to see what a restore loses.

| Time | Step | By hand |
|---|---|---|
| 11:06:46 | `terraform apply -replace=aws_instance.k3s` (T0). The plan replaces only the instance | The plan read, then `yes` |
| | The old instance is destroyed in 53 s, the new one created in 17 s, with a new IP | No |
| 11:13:09 | The shop answers over HTTPS, with an empty database | No |
| 11:13–11:18 | In Session Manager: a pod mounts the backups volume, `shopops-fetch-backups` copies the 5 dumps back from S3, the API is scaled to 0 | Yes |
| 11:18 | The restore job takes the newest dump (08:00 that day): 0 products before, 3 after, `RESTORE DONE`. The API is back to 2 pods | Yes |
| 11:19:41 | The three products are back over HTTPS (T1) | |

Recovery took **12 min 55 s**: 6 min 23 s until the shop answered over HTTPS, with nothing to do after `yes`, then 6 min 32 s of restoring by hand. DuckDNS followed the new IP, cert-manager got a new certificate, and the Sealed Secrets key saved in Parameter Store opened the sealed values already in Git: no re-sealing and no pull request, which is most of why recovery took a quarter of the setup time. `Test after backup` did not come back, as expected: the backups are daily, so a restore can lose up to a day of changes.

### Speed over the internet, 19 December

`k6 run -e BASE_URL=https://shopops-zaid.duckdns.org loadtest/shopops.js` from the laptop in Pakistan against the instance in Virginia (`us-east-1`): up to 50 shoppers, plus a product created, changed and deleted twice a second, for 2 min 31 s.

| | |
|---|---|
| Requests | 5,375 (35.5 per second), none failed |
| Checks | 5,375 of 5,375 passed |
| Response time | fastest 218 ms, median 236 ms, p90 249 ms, p95 255 ms, slowest 336 ms |
| Thresholds | All passed: p95 under 500 ms, under 1% failed, over 99% of checks passed |

Almost all of each response time is the distance: the fastest request, 218 ms, is about one round trip between Pakistan and Virginia. Taking that away leaves roughly 18 ms of the server's own time at the median and 37 ms at p95, an estimate. On the laptop, with no network in between, p95 was 8 ms. The test also made fewer requests per second than on the laptop (about 50) for the same reason: each shopper waits for its two answers and then pauses for 1 s, so a round took 1.47 s instead of about 1 s. The server was not the limit.

### Uptime, 15 to 22 December

GitHub ran the check 29 times while the instance was up, and all 29 passed. One every 15 minutes would have been about 670. The gaps between checks were 5 hours at the median and 20 hours at the longest.

So the result says that the shop answered every time it was asked, and little about the hours in between. The recovery drill shows the hole: the shop was down for about 6 minutes on 19 December and no check noticed, because the nearest ones ran at 08:39 and 16:49. The first check after the week, at 10:40 on 22 December, failed as it should: the instance had stopped itself.

### Cost

| Item | Used | Price | Cost |
|---|---|---|---|
| `m7i-flex.large` | 167.9 hours | $0.0958 per hour | $16.09 |
| Public IPv4 address | 167.9 hours | $0.005 per hour | $0.84 |
| EBS gp3 root disk, 30 GB | 174.6 hours, until `destroy` | $0.08 per GB-month | $0.56 |
| S3 copies of the backups | a few KB | $0.023 per GB-month | under $0.01 |
| **Total** | | | **about $17.50, from the credits** |

This is a calculation, not the bill: hours used times list price. It matches the estimate because the week ran exactly as long as planned.

### Leftovers, 22 December

The instance stopped itself at the time set in `week_ends_at` (05:24:27). At about 12:05 `terraform destroy` removed all 11 resources, the check for parameters under `/shopops/cloud-week` printed `[]`, and the backup bucket was gone. The scan of every region found nothing from the cloud week except the instance itself, already `terminated`. It also listed resources in other regions from other practice in the same AWS account, which are not part of ShopOps.

### Findings

- **The backups volume needs a pod before a restore.** k3s's `local-path` storage creates a volume only when a pod first mounts it, so on a rebuilt server there is nothing for `shopops-fetch-backups` to copy into until the first backup at 08:00. The runbook said the volume would exist once Argo CD had synced; [Restore from S3](runbook.md#restore-from-s3) now starts a small pod first.
- **Secret prompts.** A `read -rs` prompt shows nothing while you paste, and pasted together with the commands after it, it can take the next line as its answer. Each prompt in the runbook now has a block of its own.
- **No `amtool` on the instance.** The laptop's restore silences an alert with `amtool`; the cloud's restore steps now leave it out.
- **Let's Encrypt counts rebuilds.** Every rebuild asks for a new certificate for the same name, and Let's Encrypt issues at most 5 of those in 7 days, so "a rebuild counts as a renewal" in the risk table does not make rebuilds free. The week used 2.
- **A rebuild brings a newer Ubuntu.** The drill's plan showed a new image: a new instance starts from Canonical's newest Ubuntu 24.04, while `ignore_changes = [ami]` keeps an ordinary `apply` from replacing the server for that reason alone.
- **The uptime check ran far less often than scheduled.** On `*/15`, GitHub ran it 16 times from 15 to 19 December, all green, instead of about 400. [GitHub's documentation](https://docs.github.com/en/actions/using-workflows/events-that-trigger-workflows#schedule) says scheduled runs are delayed when it is busy, most of all at the start of every hour, and that some may be dropped. On 19 December the schedule moved to minutes 7, 22, 37 and 52, which hardly helped: one run every 5 hours instead of every 7. A scheduled workflow is not an uptime monitor; next time a service built for it should do the checking.
