# Architecture

How ShopOps fits together, why it is built this way, and what changes when it moves to the cloud. The [README](../README.md) has the short version and the commands to run it; this is the long version. Everything here runs on one laptop, for free (see the [cost report](cost-report.md)).

## At a glance

```mermaid
flowchart LR
  dev[Developer]
  browser[Browser]
  repo[GitHub repository]
  ci[GitHub Actions]
  ghcr[GHCR]
  slack[Slack channel]

  subgraph laptop[Laptop: k3d cluster]
    argo[Argo CD]
    traefik[Traefik ingress]
    subgraph ns[namespace shopops]
      web[web: Nginx, 3 pods]
      api[api: Node.js, 2 to 5 pods]
      db[(PostgreSQL)]
      jobs[backup and restore jobs]
    end
    prom[Prometheus]
    am[Alertmanager]
    grafana[Grafana]
  end

  subgraph aws[AWS us-east-1, made by Terraform]
    vpc[VPC, subnets, security groups]
    tfstate[S3 state bucket]
    role[GitHub OIDC role]
    budget[Budget alerts]
  end

  dev -->|pull request| repo
  repo -->|every pull request and push| ci
  ci -->|images, main only| ghcr
  ci -->|terraform plan via OIDC| role
  repo -->|main branch| argo
  argo -->|syncs the Helm chart| ns
  browser -->|"https://localhost:8443"| traefik
  traefik --> web
  web -->|"/api/"| api
  api --> db
  jobs --> db
  prom -->|"scrapes /metrics"| api
  prom --> am
  grafana --> prom
  am -->|webhook| slack
```

## What runs where

| Part | Where | What it does |
|---|---|---|
| **web** | `shopops` namespace, 3 pods | Nginx (non-root) serves the page and passes `/api/` to the API |
| **api** | `shopops`, 2 to 5 pods | Node.js 22 with no web framework, only the `pg` driver. `/healthz` says the process is alive, `/readyz` says it can reach the database, `/metrics` is for Prometheus. The autoscaler adds pods at 60% CPU |
| **db** | `shopops`, StatefulSet | PostgreSQL 16 on a 1 GB volume |
| **Backups** | `shopops`, CronJobs | A daily `pg_dump` at 08:00 UTC keeps the newest 7 dumps on a separate 1 GB volume. A restore test and a live restore are suspended CronJobs, started by hand |
| **Ingress** | Traefik, built into k3s | Answers on `localhost:8443` (HTTPS) and `:8081` (HTTP, which redirects) through k3d's port mapping |
| **cert-manager** | `cert-manager` namespace | Issues the HTTPS certificate from a small CA that the chart creates (a self-signed issuer signs the CA, the CA signs the site's certificate) |
| **Sealed Secrets** | `kube-system` | Turns encrypted SealedSecrets from Git into normal Secrets: the database password and the Slack webhook URL |
| **Monitoring** | `monitoring` namespace | kube-prometheus-stack: Prometheus (two days of data), Alertmanager, Grafana, kube-state-metrics |
| **Argo CD** | `argocd` namespace | Keeps the `shopops` namespace equal to the Helm chart on `main` |
| **CI** | GitHub Actions | API tests, image builds with a Trivy scan, images to GHCR from `main`, `terraform plan` |
| **AWS** | us-east-1, Terraform | A VPC with no workloads yet, the Terraform state, the role CI uses, and a budget. Nothing in it runs or costs money |

## How a change reaches the cluster

1. A branch and a pull request. CI runs on every pull request: the API tests (Node 22), a build of both images with a Trivy scan that fails on HIGH or CRITICAL findings, and `terraform fmt`, `validate` and `plan`.
2. The merge to `main`. CI builds the images again and pushes them to GHCR.
3. Argo CD notices the new commit (it checks every three minutes, or at once after a refresh), renders the chart and applies it. Anything deleted from Git is deleted from the cluster (`prune`), and anything changed by hand is changed back (`selfHeal`). The one exception is the number of API pods, which belongs to the autoscaler.
4. A rollback is `git revert` of the merge.

Two things sit outside this loop on purpose:

- **The images in the cluster are built on the laptop** and loaded with `k3d image import`, because pulling from GHCR is not needed on one machine. The GHCR images are there for the cloud week.
- **The controllers are installed once by hand:** kube-prometheus-stack, cert-manager, Sealed Secrets and Argo CD itself. Their versions and settings are in the README and `k8s/monitoring/values.yaml`; a monitoring setting takes effect only after a `helm upgrade` (the runbook has the command).

## How a request is served

1. The browser opens `https://localhost:8443`. k3d's port mapping hands the connection to Traefik.
2. Traefik ends TLS with the certificate from cert-manager and sends the request to the `web` Service. Plain HTTP on `:8081` gets a redirect to HTTPS.
3. Nginx serves the page itself, or passes `/api/` to the `api` Service on port 3000.
4. The API reads and writes PostgreSQL.

Only pods that are ready get traffic, and an API pod is ready only while it can reach the database. When the database stops, the API stays up and reports `/readyz` 503 until it comes back ([game day](game-days/2026-12-05.md), experiment 3b). The API updates one pod at a time and never drops below its current size (`maxUnavailable: 0`), and a PodDisruptionBudget keeps at least one API pod and one web pod during voluntary disruptions.

## How a problem reaches a phone

1. Prometheus scrapes the API's `/metrics` every 30 seconds (a ServiceMonitor), and kube-state-metrics reports the state of pods, Deployments, the StatefulSet and the CronJobs.
2. Six ShopOps rules watch them (a PrometheusRule in the chart): the API down, the database down, errors, slow responses, a late backup, a missing backup.
3. Alertmanager sends the ShopOps alerts and failed jobs from this namespace to Slack (an AlertmanagerConfig in the chart). Alerts that fire together arrive as one message after 30 seconds; RESOLVED arrives in the next 5-minute round; a firing alert repeats every 4 hours.
4. Every alert links to its section in the [runbook](runbook.md).

The game day measured this path: Slack within 4 minutes of a break, RESOLVED within 5 minutes of the fix.

## Secrets

- **No plain secrets in Git.** The database password and the Slack webhook URL are SealedSecrets: encrypted with the cluster's public key, so only this cluster's controller can open them. A backup of the controller's private key is kept outside Git; without it, a rebuilt cluster could not open them.
- **No AWS keys in GitHub.** CI gets short-lived credentials through GitHub's OIDC provider. Its role can read the account, and write only in the Terraform state bucket (the state and its lock), nothing more.
- **The Terraform state** lives in an S3 bucket that is versioned, encrypted, closed to the public and protected from `terraform destroy`. Local state files and variable files are never committed.

## Data and backups

- The database lives on a persistent volume (k3s's local-path storage), so a restarted pod finds its data again.
- The daily dump goes to its own volume, which stays even if the chart is removed, and the newest 7 are kept.
- A backup only counts once it has been restored: the restore test loads the newest dump into a scratch database and compares row counts.
- The live restore runs in one transaction and refuses to start while anything else is connected ([runbook](runbook.md#restore-the-live-database), drilled on the game day).
- `ShopOpsBackupLate` fires when the daily run is an hour late, `ShopOpsBackupMissing` after 26 hours without a good backup.
- The limit: the dumps sit on the same laptop as the database. That is not an off-site copy; in the cloud week they also go to S3.

## Design decisions

| Decision | Why | What it costs |
|---|---|---|
| k3d on the laptop, not EKS | Free, a full Kubernetes API, rebuilt in minutes | One node, and it sleeps with the laptop |
| Helm chart deployed by Argo CD | Git is the only source of truth; drift is undone; rollback is a revert | The controllers stay outside Argo CD and are upgraded by hand |
| PostgreSQL in a StatefulSet, not RDS | Free, and it teaches volumes, backups and restores | Backups, failover and upgrades are ours to do |
| Traefik with cert-manager and a local CA | Real HTTPS on `localhost` without a domain | The browser must be told to trust the CA |
| Sealed Secrets | Secrets can be reviewed and versioned in Git like everything else | Tied to one cluster's key, so the key backup matters |
| kube-prometheus-stack with Slack | The usual open-source stack, and an alert reaches a phone | Heavy for a laptop; two days of data only |
| No NAT gateway or load balancer in AWS | They would cost about $33 and $16 a month at list price ([cost report](cost-report.md)) | Nothing runs in AWS yet |
| OIDC for CI | No long-lived AWS keys to leak or rotate | The role has to be set up in Terraform first |
| Images built on the laptop | No registry needed, works offline | What runs locally is not the image CI scanned |

## Living on a laptop

The cluster runs in Docker Desktop's virtual machine, which stops while the Mac sleeps. Three things follow, each found the hard way:

- **Timers count only awake time.** The daily backup can start days late ([postmortem](postmortems/2026-11-25-missed-backup.md)), and Kubernetes controllers renew their one-hour tokens late, so Argo CD shows `Degraded` for 15 seconds after a long sleep ([game day follow-up](game-days/2026-12-05.md#after-the-game-day-argo-cd-said-degraded)).
- **Data is stale after every sleep.** Alert rules are written to be false when their data is old, so sleep does not page. The flip side: a problem that starts during sleep pages only after the laptop has been awake for about 10 minutes ([runbook](runbook.md#after-the-laptop-wakes-up-or-restarts)).
- **One node, one disk.** The PodDisruptionBudgets and two API pods protect against planned disruptions, not against the laptop itself.

## The cloud week

Before the AWS Free plan ends (about 20 March 2027), ShopOps will run for one week on k3s on a single EC2 instance in this VPC, then be destroyed. The [cost report](cost-report.md#the-cloud-week-what-it-will-cost) has the estimate: about $17.50 from the credits. What changes:

- The cluster pulls the images CI pushed to GHCR instead of images built on the laptop.
- The backups are also copied to S3, off the machine.
- The instance gets a public IPv4 address behind the `web` security group that Terraform already has, which lets in only HTTP and HTTPS.
- At the end: `terraform destroy` and a scan of every region, so that nothing is left running.

The full plan, and later its results, is in [cloud-week.md](cloud-week.md).

## Further reading

- [README](../README.md): how to run it, the alerts, backups and the load test
- [Runbook](runbook.md): what to do when an alert fires
- [Game day report](game-days/2026-12-05.md): breaking it on purpose, and what that found
- [Postmortem of the first missed backup](postmortems/2026-11-25-missed-backup.md)
- [Cost report](cost-report.md): what it costs and what keeps it free
- [infra/README](../infra/README.md): the Terraform part
