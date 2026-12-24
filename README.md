# ShopOps Platform

**A production-style DevOps platform for a small inventory app — built step by step, the way a platform team would.**

> 🎫 **PLAT-101 · Priority: High**
> The inventory team deploys by hand: SSH into a server, `git pull`, restart. Every release causes downtime, there is no monitoring, and secrets live in the code.
> **Goal:** an automated, secure and observable platform. Every push is tested, built and deployed with zero downtime. If something breaks, an alert fires and a rollback is one click away.

The application itself is deliberately small. The interesting part is everything around it.

📖 Full write-up with screenshots and lessons learned: **[ShopOps case study](https://zaidmuzaffar.github.io/projects/shopops-platform.html)**

---

## Architecture

```
 Developer ── pull request ──▶ GitHub Actions (CI)
                                 ├─ test → build → Trivy scan → push image to GHCR (main only)
                                 └─ terraform fmt → validate → plan (AWS via OIDC, no stored keys)
             merge to main
                   │
                   ▼
 Argo CD (GitOps) ── sync ──▶ Kubernetes (k3d, local)
                                 Traefik ingress: https://localhost:8443 (HTTP :8081 redirects)
                                  ├─ web   Nginx × 3
                                  ├─ api   Node.js, 2–5 pods (autoscaled on CPU)
                                  └─ db    PostgreSQL StatefulSet + persistent volume
                                           daily pg_dump backups (CronJob) + restore test

 Prometheus ── scrapes api /metrics every 30 s, evaluates 6 alert rules ──▶ Grafana dashboard
     └─ firing alerts ──▶ Alertmanager ──▶ Slack (phone)

 Terraform ──▶ AWS: VPC (2 AZs, no NAT gateway) · tiered security groups ·
               S3 state with locking · GitHub OIDC role · budget alerts
```

The [architecture document](docs/architecture.md) explains each part, how a change, a request and an alert travel through the system, the design decisions and their costs, and what changes in the cloud.

## Roadmap

| Phase | What | Status |
|---|---|---|
| 0 | App, repository layout, tests | ✅ |
| 1 | Docker: multi-stage, non-root images, docker-compose | ✅ |
| 2 | CI: GitHub Actions — tests, build, Trivy scan, push to GHCR | ✅ |
| 3 | Terraform + AWS: VPC, security groups, S3 state, GitHub OIDC (read-only CI role), budgets | ✅ |
| 4 | Kubernetes: k3d, Helm chart, ingress, probes, autoscaling, disruption budgets | ✅ |
| 5 | GitOps with Argo CD: auto-sync, prune, self-heal, rollback by `git revert` | ✅ |
| 6 | Observability: `/metrics`, Prometheus, Grafana dashboard, alert rules | ✅ |
| 7 | Security & reliability: backups with a restore test, sealed secrets, TLS, k6 load test | ✅ |
| 8 | Docs and operations: architecture, runbook, incident postmortem, game day, cost report, alerts to Slack | ✅ |
| ☁️ | [Cloud week](docs/cloud-week.md): the same platform on AWS for 7 days, one lost server, then removed | ✅ |

Every finished phase is tagged (`phase-0` … `phase-8`). Open a tag on GitHub to see the repository exactly as it was at that point.

**The cloud week.** From 15 to 22 December 2026 the platform ran on AWS: k3s on one EC2 instance, deployed by Argo CD from this repository, with a Let's Encrypt certificate and backups in S3. Measured ([all results](docs/cloud-week.md#results)):

- **Recovery:** the server was destroyed on purpose, and the shop and its data were back in 12 min 55 s.
- **Load:** 5,375 requests from Pakistan to Virginia, none failed, p95 255 ms.
- **Cost:** about $17.50 of free credits, calculated from the hours used.
- **Cleanup:** all 11 resources destroyed, and nothing from the week left in any region.

**What it costs.** Nothing paid so far. The cluster runs on the laptop, CI and images are free for a public repository, and AWS is paid from Free Tier credits: about $17.50 for the cloud week, and $5.30 before it, almost all of that by disks left over from a course before ShopOps, found and deleted while writing the [cost report](docs/cost-report.md). The report also covers what keeps it free, what a week in the cloud costs, and what the same platform would cost a company.

## The app

| Part | Tech | Path |
|---|---|---|
| Inventory API | Node.js (no framework), PostgreSQL | `app/api` |
| Web UI | HTML, CSS, JavaScript | `app/web` |

**API**

| Method | Path | Purpose |
|---|---|---|
| GET | `/api/products` | List products |
| POST | `/api/products` | Create `{ name, category, price, quantity }` |
| GET / PATCH / DELETE | `/api/products/:id` | Read / update / delete one product |
| GET | `/api/version` | Running version |
| GET | `/healthz` | Liveness — the process is alive |
| GET | `/readyz` | Readiness — the app can serve traffic (database reachable) |
| GET | `/metrics` | Prometheus metrics — requests, latency, memory, CPU, version |

**Configuration** (environment variables only)

| Variable | Default | Meaning |
|---|---|---|
| `PORT` | `3000` | HTTP port |
| `DATABASE_URL` | *(empty)* | PostgreSQL URL. Empty = in-memory store |
| `WEB_DIR` | *(empty)* | Serve the web UI from this folder (local development) |
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn`, `error` |
| `APP_VERSION` | from `package.json` | Version shown by `/api/version` |

## Run with Docker (recommended)

```bash
cp .env.example .env          # then set a password in .env
docker compose up -d --build  # db + api + web
docker compose ps             # all three should show (healthy)
```

Open **http://localhost:8080**. Logs: `docker compose logs -f api`. Stop: `docker compose down` (data is kept).

| Image | Base | Runs as | Notes |
|---|---|---|---|
| `shopops-api` | `node:22-alpine` | `node` | multi-stage, read-only filesystem |
| `shopops-web` | `nginx:stable-alpine-slim` (official, made non-root) | uid 101 | serves UI, proxies `/api` |

## Run on Kubernetes (k3d)

Needs Docker, [k3d](https://k3d.io), `kubectl` and `helm`. Everything runs on your machine. On a Mac, run `setopt interactivecomments` in the terminal first: the blocks below contain `#` comments, and zsh otherwise runs them as part of the command.

```bash
# 1. Local cluster (1 server + 1 agent), ingress on localhost:8081 (HTTP) and :8443 (HTTPS)
k3d cluster create shopops --agents 1 -p "8081:80@loadbalancer" -p "8443:443@loadbalancer"

# 2. Build the images and load them into the cluster (no registry needed)
docker build -t shopops-api:0.6.0 app/api
docker build -t shopops-web:0.6.0 app/web
k3d image import shopops-api:0.6.0 shopops-web:0.6.0 -c shopops

# 3. Namespace, Sealed Secrets, and the database password sealed for YOUR cluster
#    (the value in values.yaml opens only on the cluster it was sealed for; letters and numbers only)
kubectl create namespace shopops
helm repo add sealed-secrets https://bitnami.github.io/sealed-secrets
helm install sealed-secrets sealed-secrets/sealed-secrets -n kube-system --version 2.22.0 \
  --set-string fullnameOverride=sealed-secrets-controller
echo -n 'changeme123' | kubeseal --raw --namespace shopops --name shopops-db
#    -> put the printed value into db.sealedPassword in k8s/helm/shopops/values.yaml (in your fork)

# 4. Monitoring stack and cert-manager (the chart ships alert rules and a dashboard for the
#    first; the second issues and renews its HTTPS certificate)
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm install monitoring prometheus-community/kube-prometheus-stack -n monitoring --create-namespace \
  -f k8s/monitoring/values.yaml
helm install cert-manager oci://quay.io/jetstack/charts/cert-manager --version v1.21.3 \
  -n cert-manager --create-namespace --set crds.enabled=true

# 5. Argo CD, then hand the app to it: from now on the cluster follows the main branch
kubectl create namespace argocd
kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
kubectl -n argocd wait --for=condition=Available deployment --all --timeout=300s
kubectl apply -f argocd/shopops-app.yaml
```

Open **https://localhost:8443** (plain HTTP on :8081 redirects there). The certificate is signed by a small CA the chart creates, so the browser warns until you trust that CA. To check it from the terminal instead:

```bash
kubectl -n shopops get secret shopops-local-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > shopops-local-ca.crt
curl --cacert shopops-local-ca.crt https://localhost:8443/api/products
```

Without Argo CD, install the chart directly: `helm install shopops k8s/helm/shopops -n shopops` (add `--set monitoring.enabled=false` and `--set ingress.tls.enabled=false` for the parts of step 4 you skipped).

**Monitoring.** Grafana: `kubectl -n monitoring port-forward svc/monitoring-grafana 3001:80`, then open http://localhost:3001 (user `admin`, password from `kubectl -n monitoring get secret monitoring-grafana -o jsonpath="{.data.admin-password}" | base64 -d`). The dashboard is **ShopOps / API (RED)**.

| Alert | Fires when | Severity |
|---|---|---|
| `ShopOpsApiUnavailable` | no API pod is ready to take traffic for 2 minutes | critical |
| `ShopOpsDatabaseDown` | the database pod is not ready for 2 minutes | critical |
| `ShopOpsApiHighErrorRate` | more than 5% of requests fail (5xx) for 5 minutes | warning |
| `ShopOpsApiSlow` | p95 latency is above 500 ms for 10 minutes | warning |
| `ShopOpsBackupLate` | the daily backup is more than an hour past its slot and has not started | warning |
| `ShopOpsBackupMissing` | no successful database backup for 26 hours | warning |

What to do when one fires, and how to run backups, restore tests, a restore of the live database and silences by hand, is in the [runbook](docs/runbook.md). Each alert, and each Slack message, links to its section. Both were tested by breaking the API and the database on purpose: see the [game day report](docs/game-days/2026-12-05.md), which found a crash on database loss, a silent-outage gap in the alerts and a misleading runbook row, all fixed the same day.

**Alerts on your phone.** Alertmanager posts these alerts, and any failed job (a backup, the restore test or a restore), to a Slack channel: red when they fire, green when they are resolved. The webhook URL is a SealedSecret like the database password. (Telegram was the first plan, but it is blocked in Pakistan.) To send them to your own Slack:

```bash
# 1. Create a free Slack workspace with an #alerts channel. At https://api.slack.com/apps:
#    Create New App → From scratch → Incoming Webhooks → On → Add New Webhook → #alerts.
#    Copy the webhook URL: it is a secret.
read -s SLACK_URL                                 # paste the URL; nothing is shown
curl -s -X POST -H 'Content-type: application/json' --data '{"text":"Hello from ShopOps"}' "$SLACK_URL"; echo
#    -> "ok", and the message appears in #alerts
echo -n "$SLACK_URL" | kubeseal --raw --namespace shopops --name shopops-slack
unset SLACK_URL
#    -> put the sealed value into alerting.slack.sealedWebhookURL in k8s/helm/shopops/values.yaml
#    In the Slack app, set #alerts to notify on "All new messages" to get push notifications.

# 2. Once Argo CD has synced, send a test alert straight to Alertmanager:
kubectl -n monitoring exec alertmanager-monitoring-kube-prometheus-alertmanager-0 -c alertmanager -- \
  amtool alert add alertname=ShopOpsTest namespace=shopops severity=warning \
  --annotation='summary="Test alert"' --alertmanager.url=http://localhost:9093
```

**HTTPS.** cert-manager issues the site certificate and renews it before it expires. On a local cluster it is signed by a small CA the chart creates; in the cloud a Let's Encrypt issuer takes its place, and the Ingress stays the same. Plain HTTP only redirects to HTTPS.

**Secrets.** The database password is in Git only as a SealedSecret: encrypted with the cluster's public key and opened only by the Sealed Secrets controller inside the cluster. Back up the controller's private key somewhere safe outside Git (`kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml`): without it, the sealed password cannot be opened after a cluster rebuild.

**Backups.** A CronJob runs `pg_dump` every day at 08:00 UTC and keeps the newest 7 dumps on their own volume, which neither Helm nor Argo CD will ever delete. A backup only counts once it has been restored, so the chart also ships a restore test: it restores the newest dump into a scratch database and compares row counts. For real data loss, a third job restores a dump into the live database ([runbook](docs/runbook.md#restore-the-live-database)). Each run first waits up to 3 minutes for the database, so a backup that starts while the cluster is still waking up does not fail. On a laptop that sleeps, a run can also start late; the [postmortem of the first missed backup](docs/postmortems/2026-11-25-missed-backup.md) explains why and how the alert caught it.

```bash
kubectl -n shopops create job --from=cronjob/db-backup backup-now           # back up now
kubectl -n shopops create job --from=cronjob/db-restore-test restore-test   # prove it restores
kubectl -n shopops logs job/restore-test                                    # ends with RESTORE TEST PASSED
```

**Load test.** [k6](https://k6.io) plays shoppers browsing the products and staff changing stock at the same time, for about 2.5 minutes, and fails if more than 1% of requests fail or p95 latency goes above 500 ms (the same line as the `ShopOpsApiSlow` alert). Products the test creates are deleted again.

```bash
k6 run -e SMOKE=1 loadtest/shopops.js    # quick check that everything answers
k6 run loadtest/shopops.js               # the real test; watch: kubectl -n shopops get hpa api -w
```

## Run without Docker

```bash
cd app/api
npm install
npm test                          # 15 tests
WEB_DIR=../web npm start          # http://localhost:3000  (in-memory store)
```

With a real PostgreSQL:

```bash
docker run -d --name shopops-db -e POSTGRES_PASSWORD=devpass -e POSTGRES_DB=shopops -p 5432:5432 postgres:16-alpine
DATABASE_URL=postgres://postgres:devpass@localhost:5432/shopops WEB_DIR=../web npm start
```

## Repository layout

```
app/api           Inventory API + tests + Dockerfile
app/web           Web UI + Nginx config + Dockerfile
compose.yaml      Local stack (db, api, web)
.github/          CI workflow: tests, image builds, Trivy scan, Terraform plan
infra/            Terraform for AWS (phase 3)
k8s/base/         Plain Kubernetes manifests with Kustomize (phase 4)
k8s/helm/shopops  Helm chart: app, alerts, dashboard, backups, sealed secret, TLS (phases 4–8)
k8s/monitoring    Settings for the monitoring stack: Prometheus, Grafana, Alertmanager (phases 6, 8)
argocd/           Argo CD application (phase 5)
loadtest/         k6 load test (phase 7)
docs/             Architecture, phase notes, the runbook, postmortems, game day reports, cost report
```

## Author

**Zaid Muzaffar** — Cloud & DevOps Engineer · [zaidmuzaffar.github.io](https://zaidmuzaffar.github.io) · [LinkedIn](https://www.linkedin.com/in/zaid-muzaffar-57329237a/)
