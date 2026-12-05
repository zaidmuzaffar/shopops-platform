# Runbook

This page says what to do when an alert fires, and how to do routine jobs by hand. Every alert that reaches Slack links to its section here.

The cluster runs on a laptop. So first ask whether the laptop has just woken up or restarted: most surprises so far came from that (see the [missed-backup postmortem](postmortems/2026-11-25-missed-backup.md)). All commands use the `shopops` namespace and run from the repository root.

- [First five minutes](#first-five-minutes)
- Alerts: [ShopOpsApiUnavailable](#shopopsapiunavailable) · [ShopOpsApiHighErrorRate](#shopopsapihigherrorrate) · [ShopOpsApiSlow](#shopopsapislow) · [ShopOpsBackupLate](#shopopsbackuplate) · [ShopOpsBackupMissing](#shopopsbackupmissing) · [KubeJobFailed](#kubejobfailed) · [Alerts that stay out of Slack](#alerts-that-stay-out-of-slack)
- Routine work: [Run a backup now](#run-a-backup-now) · [Test a restore](#test-a-restore) · [After the laptop wakes up or restarts](#after-the-laptop-wakes-up-or-restarts) · [Silence alerts during planned work](#silence-alerts-during-planned-work) · [Send a test alert](#send-a-test-alert)

## First five minutes

1. Read the alert in Slack: which alert it is, how long it has been firing, and whether others fired with it.
2. Check whether anything in the cluster is unhealthy, and whether Argo CD is in sync:
   ```bash
   kubectl get pods -A | grep -v -e Running -e Completed   # only the pods that are not fine
   kubectl -n argocd get application shopops                # Synced and Healthy?
   ```
3. If the laptop has just woken up or restarted, read [After the laptop wakes up or restarts](#after-the-laptop-wakes-up-or-restarts) before anything else.
4. Look at the data. Each tool is one port-forward away:

   | View | Command | Then open |
   |---|---|---|
   | Grafana dashboard "ShopOps / API (RED)" | `kubectl -n monitoring port-forward svc/monitoring-grafana 3001:80` | http://localhost:3001 |
   | Prometheus | `kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090` | http://localhost:9090 |
   | Alertmanager | `kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-alertmanager 9093` | http://localhost:9093 |
   | Argo CD | `kubectl -n argocd port-forward svc/argocd-server 8080:443` | https://localhost:8080 |

Several sections below use `amtool`, Alertmanager's command-line tool. It is installed inside the Alertmanager pod, not on the laptop, so define this once per terminal:

```bash
amtool() { kubectl -n monitoring exec alertmanager-monitoring-kube-prometheus-alertmanager-0 -c alertmanager -- amtool --alertmanager.url=http://localhost:9093 "$@"; }
```

## ShopOpsApiUnavailable

**Severity:** critical. **Meaning:** for 2 minutes Prometheus could not scrape a single API pod, so users get errors or nothing at all.

```bash
kubectl -n shopops get pods -l app=api
kubectl -n shopops describe deployment api | tail -20   # events: image pulls, probes, scheduling
kubectl -n shopops logs deployment/api --tail=50
```

| What you see | Likely cause | What to do |
|---|---|---|
| `CrashLoopBackOff` or `Error` | a bad release, or a setting the API cannot start with | Revert the commit that caused it (`git revert`, push) and let Argo CD sync |
| `Pending`, `Unknown` or `ContainerCreating` | the node is still coming back after sleep or a restart | Wait 2–5 minutes ([laptop section](#after-the-laptop-wakes-up-or-restarts)) |
| `ImagePullBackOff` | the image tag does not exist in GHCR | Compare the tag in `values.yaml` with the images CI has pushed |
| `Running` but not `Ready` | readiness fails, usually because the database is down | See [ShopOpsApiHighErrorRate](#shopopsapihigherrorrate) |

## ShopOpsApiHighErrorRate

**Severity:** warning. **Meaning:** for 5 minutes more than 5% of API requests returned a 5xx error.

```bash
kubectl -n shopops logs deployment/api --tail=100 | grep -i error
kubectl -n shopops get pods -l app=db
kubectl -n shopops exec db-0 -- pg_isready                # "accepting connections"?
```

- **The database is down or restarting:** every query fails. `kubectl -n shopops logs db-0 --tail=50` and the pod's events show why.
- **The API cannot log in** (`password authentication failed` in the API logs): the password in the SealedSecret and the one in the database no longer match.
- **A bad release:** revert it.

The "Responses by status code" panel in Grafana shows which routes fail and since when.

## ShopOpsApiSlow

**Severity:** warning. **Meaning:** for 10 minutes the slowest 5% of requests took longer than 500 ms. For comparison, the load test ran at about 50 requests per second with a p95 of 8 ms.

```bash
kubectl -n shopops get hpa api      # replicas, and CPU against the 60% target
kubectl top pods -n shopops         # CPU and memory per pod
```

- **The pods are short of CPU:** the autoscaler should add pods. If it is already at its maximum (5), raise `api.autoscaling.maxReplicas` or the CPU request in `values.yaml`.
- **The database is slow:** look at `db-0`'s CPU and logs.
- **The laptop itself is busy:** other apps slow the whole cluster down. Check whether the dashboard's latency drops when they close.

## ShopOpsBackupLate

**Severity:** warning. **Meaning:** the daily backup is more than an hour past its slot (08:00 UTC) and has not started.

On this laptop the usual cause is sleep. The CronJob controller only counts time while the laptop is awake, so the run waits. Nothing has failed; the controller just has not looked yet ([postmortem](postmortems/2026-11-25-missed-backup.md)). Any change to the CronJob makes it look again:

```bash
kubectl -n shopops get cronjob db-backup -o jsonpath='{.status.lastScheduleTime}  {.status.lastSuccessfulTime}{"\n"}'
kubectl -n shopops annotate cronjob db-backup poked-at="$(date -u +%FT%TZ)" --overwrite
sleep 20; kubectl -n shopops get jobs
```

A job named after today's slot appears (for example `db-backup-29936640`) and completes within seconds. The alert clears a few minutes later.

If no job appears, check that the CronJob is not suspended (the `SUSPEND` column of `kubectl -n shopops get cronjob db-backup`), then [run a backup now](#run-a-backup-now).

## ShopOpsBackupMissing

**Severity:** warning. **Meaning:** no backup has succeeded for 26 hours.

First find out whether the backup never started or started and failed:

```bash
kubectl -n shopops get cronjob db-backup -o jsonpath='{.status.lastScheduleTime}  {.status.lastSuccessfulTime}{"\n"}'
kubectl -n shopops get jobs
```

- **No job for the missed slot:** it never started. The fix is the same as for [ShopOpsBackupLate](#shopopsbackuplate).
- **A job with status `Failed`:** read why:
  ```bash
  kubectl -n shopops logs -l job-name=<job name> --prefix
  ```
  - `could not translate host name "db"` or `connection refused`: cluster DNS or the database was not up yet. The job now waits 3 minutes for the database, so this should be rare. Start a new run once `db-0` is ready.
  - `password authentication failed`: the SealedSecret and the database disagree.

Either way, finish by [running a backup now](#run-a-backup-now) and checking that the alert clears.

## KubeJobFailed

**Severity:** warning. This rule comes with kube-prometheus-stack; only failures in this namespace go to Slack. **Meaning:** a Job here failed, so the backup or the restore test.

```bash
kubectl -n shopops get jobs
kubectl -n shopops logs -l job-name=<job name> --prefix
```

Fix the cause (for backups, see [ShopOpsBackupMissing](#shopopsbackupmissing)). Then delete the failed Job: the alert clears once no failed Job is left.

```bash
kubectl -n shopops delete job <job name>
```

## Alerts that stay out of Slack

Alertmanager only sends this namespace's ShopOps alerts and `KubeJobFailed` to Slack. The rest of kube-prometheus-stack's rules still run, and on this laptop you will see:

- `Watchdog`: always firing, on purpose. It proves that the alert pipeline works.
- `NodeClockNotSynchronising`: the node's clock after the laptop has slept (the node lives in Docker Desktop's virtual machine). Harmless here.

`KubeControllerManagerDown`, `KubeSchedulerDown` and `KubeProxyDown` are switched off in `k8s/monitoring/values.yaml`. k3s runs those components inside its own server, so Prometheus can never scrape them, and the alerts would fire forever.

To list everything that is firing:

```bash
amtool alert query
```

## Run a backup now

```bash
JOB=backup-$(date +%Y%m%d-%H%M)
kubectl -n shopops create job --from=cronjob/db-backup "$JOB"
kubectl -n shopops wait --for=condition=complete "job/$JOB" --timeout=300s
kubectl -n shopops logs "job/$JOB"      # "Backup written: /backups/shopops-....dump"
```

A backup started by hand counts for `ShopOpsBackupMissing` too.

## Test a restore

The suspended `db-restore-test` CronJob restores the newest dump into a scratch database and compares row counts with the live one:

```bash
JOB=restore-test-$(date +%Y%m%d-%H%M)
kubectl -n shopops create job --from=cronjob/db-restore-test "$JOB"
sleep 5; kubectl -n shopops logs -f "job/$JOB"   # should end with RESTORE TEST PASSED
```

If the data changed after the newest backup, the counts differ and the test fails, which is expected. Take a fresh backup first, then test.

## After the laptop wakes up or restarts

The cluster runs inside Docker Desktop's virtual machine. That machine is frozen while the Mac sleeps, so the cluster pauses with it. After a restart, Docker Desktop only starts by itself if "Start Docker Desktop when you sign in" is on.

```bash
k3d cluster list                                         # shopops 1/1? If 0/1: k3d cluster start shopops
kubectl get nodes
kubectl get pods -A | grep -v -e Running -e Completed    # wait until only the header line is left
```

- **`connection refused` from kubectl:** the cluster is not running. Start Docker Desktop.
- **In the first few minutes:** pods show `Unknown`, `ContainerCreating` or `Pending`, and cert-manager and svclb-traefik restart. They settle by themselves within 2–5 minutes.
- **The backup:** a run missed during a restart starts as soon as the cluster is back. After plain sleep it may keep waiting instead (see [ShopOpsBackupLate](#shopopsbackuplate)).
- **Port-forwards** (Grafana and the rest) do not survive; start them again.

## Silence alerts during planned work

A silence stops notifications for matching alerts without changing any rule. This is useful during a game day or maintenance.

```bash
amtool silence add alertname=ShopOpsApiUnavailable --duration=30m --comment="planned work"
amtool silence query
amtool silence expire <silence id>      # end it early
```

## Send a test alert

```bash
amtool alert add alertname=ShopOpsTest namespace=shopops severity=warning \
  --annotation='summary="Test alert from the runbook"'
```

A red FIRING message appears in #alerts within about 30 seconds, and a green RESOLVED message about 5 minutes later.
