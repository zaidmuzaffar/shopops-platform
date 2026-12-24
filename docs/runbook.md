# Runbook

This page says what to do when an alert fires, and how to do routine jobs by hand. Every alert that reaches Slack links to its section here.

The cluster runs on a laptop. So first ask whether the laptop has just woken up or restarted: many surprises so far came from that (see the [missed-backup postmortem](postmortems/2026-11-25-missed-backup.md)). All commands use the `shopops` namespace and run from the repository root.

Copy whole blocks. They contain no `#` comments and no `<placeholders>`, so they run as they are in zsh (the macOS default) and in bash. Where a block needs a name from you, its first line sets it, for example `JOB=...`: change that line. The [game day of 2026-12-05](game-days/2026-12-05.md) showed why: zsh runs a pasted comment as part of the command.

- [First five minutes](#first-five-minutes)
- Alerts: [ShopOpsApiUnavailable](#shopopsapiunavailable) · [ShopOpsDatabaseDown](#shopopsdatabasedown) · [ShopOpsApiHighErrorRate](#shopopsapihigherrorrate) · [ShopOpsApiSlow](#shopopsapislow) · [ShopOpsBackupLate](#shopopsbackuplate) · [ShopOpsBackupMissing](#shopopsbackupmissing) · [KubeJobFailed](#kubejobfailed) · [Alerts that stay out of Slack](#alerts-that-stay-out-of-slack)
- Routine work: [Run a backup now](#run-a-backup-now) · [Test a restore](#test-a-restore) · [Restore the live database](#restore-the-live-database) · [After the laptop wakes up or restarts](#after-the-laptop-wakes-up-or-restarts) · [Silence alerts during planned work](#silence-alerts-during-planned-work) · [Send a test alert](#send-a-test-alert) · [Cloud week](#cloud-week)

## First five minutes

1. Read the alert in Slack: which alert it is, how long it has been firing, and whether others fired with it.
2. Check whether anything in the cluster is unhealthy, and whether Argo CD is in sync:
   ```bash
   kubectl get pods -A | grep -v -e Running -e Completed
   kubectl -n argocd get application shopops
   ```
   The first command lists only the pods that are not fine. The second should say `Synced` and `Healthy`, but that only means the cluster matches Git. On the game day it said `Synced Healthy` while the whole API was scaled to 0, because the number of API pods belongs to the autoscaler and is not in Git. The alerts tell you whether users are fine; Argo CD does not.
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

**Severity:** critical. **Meaning:** for 2 minutes no API pod has been ready to take traffic, or Prometheus could not reach any of them, so users get errors. The Slack message arrives about 3 minutes after the API stops answering.

```bash
kubectl -n shopops get deployment,pods -l app=api
kubectl -n shopops describe deployment api | tail -20
kubectl -n shopops logs deployment/api --tail=50
```

The second command ends with the latest events: scaling, image pulls, probes, scheduling.

| What you see | Likely cause | What to do |
|---|---|---|
| Deployment `0/0` and no API pods | someone scaled the API to 0. The autoscaler never scales up from 0, and Argo CD still shows `Synced Healthy` | `kubectl -n shopops scale deployment api --replicas=2` |
| Pods `Running` but `0/1` | the API runs but cannot reach the database | [ShopOpsDatabaseDown](#shopopsdatabasedown) has usually fired too: go there |
| `CrashLoopBackOff` or `Error` | read why the last run ended: `kubectl -n shopops logs deployment/api --previous --tail=30`. Database errors: see [ShopOpsDatabaseDown](#shopopsdatabasedown). Anything else: a bad release, or a setting the API cannot start with | For a bad release only: revert the commit (`git revert`, push) and let Argo CD sync |
| `Pending`, `Unknown` or `ContainerCreating` | the node is still coming back after sleep or a restart | Wait 2–5 minutes ([laptop section](#after-the-laptop-wakes-up-or-restarts)) |
| `ErrImagePull`, `ImagePullBackOff` or `ErrImageNeverPull` | the image tag in `values.yaml` was never loaded into the cluster: it runs images built on the laptop, not images from GHCR | Build and load that tag (`docker build`, then `k3d image import`, as in the README) |

If no row matches, do not start another section's procedure. Read the namespace's latest events instead:

```bash
kubectl -n shopops get events --sort-by=.lastTimestamp | tail -20
```

## ShopOpsDatabaseDown

**Severity:** critical. **Meaning:** for 2 minutes the database pod `db-0` has not been ready. The API keeps running but reports itself not ready, so Kubernetes sends it no traffic and [ShopOpsApiUnavailable](#shopopsapiunavailable) fires as well. The data itself is safe on the `data-db-0` volume.

```bash
kubectl -n shopops get statefulset,pods -l app=db
kubectl -n shopops describe statefulset db | tail -15
kubectl -n argocd get application shopops -o jsonpath='{.spec.syncPolicy}{"\n"}'
```

The last command prints `{"automated":{"prune":true,"selfHeal":true}}` while Argo CD repairs manual changes by itself, and `{}` when its auto-sync is off.

| What you see | Likely cause | What to do |
|---|---|---|
| StatefulSet `0/0` and no `db-0` | the database was scaled to 0. Argo CD puts it back within seconds, unless its auto-sync is off (`{}` above) | Turn auto-sync back on: `kubectl apply -f argocd/shopops-app.yaml`. Argo CD then starts `db-0` (it took 2 seconds on the game day). Without Argo CD: `kubectl -n shopops scale statefulset db --replicas=1` |
| `db-0` in `CrashLoopBackOff` | PostgreSQL cannot start | `kubectl -n shopops logs db-0 --previous --tail=50` says why |
| `db-0` `Pending` | its volume cannot be attached, or the node is not ready | `kubectl -n shopops describe pod db-0` and read the events at the end |
| `db-0` `Running` but `0/1` | PostgreSQL is starting, or recovering after a hard stop | Wait a minute; `kubectl -n shopops logs db-0 --tail=50` shows its progress |

When `db-0` is ready again, the API reconnects by itself within a few seconds; nothing needs a restart. Check that both API pods show `1/1`:

```bash
kubectl -n shopops get pods -l app=api
```

Before version 0.6.0 the API crashed when the database went away, and after the database was back one pod still needed 90 seconds to return ([game day of 2026-12-05](game-days/2026-12-05.md#experiment-3-the-database-is-down)).

## ShopOpsApiHighErrorRate

**Severity:** warning. **Meaning:** for 5 minutes more than 5% of API requests returned a 5xx error.

```bash
kubectl -n shopops logs deployment/api --tail=100 | grep -i error
kubectl -n shopops get pods -l app=db
kubectl -n shopops exec db-0 -- pg_isready
```

`pg_isready` should answer `accepting connections`.

- **The database is down or restarting:** every query fails. See [ShopOpsDatabaseDown](#shopopsdatabasedown).
- **The API cannot log in** (`password authentication failed` in the API logs): the password in the SealedSecret and the one in the database no longer match.
- **A bad release:** revert it.

The "Responses by status code" panel in Grafana shows which routes fail and since when.

## ShopOpsApiSlow

**Severity:** warning. **Meaning:** for 10 minutes the slowest 5% of requests took longer than 500 ms. For comparison, the load test ran at about 50 requests per second with a p95 of 8 ms.

```bash
kubectl -n shopops get hpa api
kubectl top pods -n shopops
```

The first shows the number of API pods and their CPU against the 60% target; the second shows CPU and memory per pod.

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

A job named after the latest missed slot appears (for example `db-backup-29936640`) and completes within seconds. Only that one slot runs: if the laptop slept through several, the earlier ones are skipped. The alert clears a few minutes later.

If no job appears, check that the CronJob is not suspended (the `SUSPEND` column of `kubectl -n shopops get cronjob db-backup`), then [run a backup now](#run-a-backup-now).

## ShopOpsBackupMissing

**Severity:** warning. **Meaning:** no backup has succeeded for 26 hours.

First find out whether the backup never started or started and failed:

```bash
kubectl -n shopops get cronjob db-backup -o jsonpath='{.status.lastScheduleTime}  {.status.lastSuccessfulTime}{"\n"}'
kubectl -n shopops get jobs
```

- **No job for the missed slot:** it never started. The fix is the same as for [ShopOpsBackupLate](#shopopsbackuplate).
- **A job with status `Failed`:** read why. Put its name from the list above into the first line:
  ```bash
  JOB=db-backup-29936640
  kubectl -n shopops logs -l job-name="$JOB" --prefix
  ```
  - `could not translate host name "db"` or `connection refused`: cluster DNS or the database was not up yet. The job now waits 3 minutes for the database, so this should be rare. Start a new run once `db-0` is ready.
  - `password authentication failed`: the SealedSecret and the database disagree.

Either way, finish by [running a backup now](#run-a-backup-now) and checking that the alert clears.

## KubeJobFailed

**Severity:** warning. This rule comes with kube-prometheus-stack; only failures in this namespace go to Slack. **Meaning:** a Job here failed: the backup, the restore test or a restore.

Find the failed job in the list, put its name into the `JOB=` line, and read its log:

```bash
kubectl -n shopops get jobs
JOB=db-backup-29936640
kubectl -n shopops logs -l job-name="$JOB" --prefix
```

Fix the cause (for backups, see [ShopOpsBackupMissing](#shopopsbackupmissing)). Then delete the failed Job: the alert clears once no failed Job is left.

```bash
kubectl -n shopops delete job "$JOB"
```

## Alerts that stay out of Slack

Alertmanager only sends this namespace's ShopOps alerts and `KubeJobFailed` to Slack. The rest of kube-prometheus-stack's rules still run, and on this laptop you will see:

- `Watchdog`: always firing, on purpose. It proves that the alert pipeline works.
- `NodeClockNotSynchronising`: the node's clock after the laptop has slept (the node lives in Docker Desktop's virtual machine). Harmless here.

`KubeControllerManagerDown`, `KubeSchedulerDown` and `KubeProxyDown` are switched off in `k8s/monitoring/values.yaml`. k3s runs those components inside its own server, so Prometheus can never scrape them, and the alerts would fire forever. The monitoring stack is a Helm release outside Argo CD, so a change to that file only takes effect after an upgrade (on the game day the three alerts were still firing after the merge, until this ran):

```bash
helm upgrade monitoring prometheus-community/kube-prometheus-stack -n monitoring --version 93.3.1 --reuse-values -f k8s/monitoring/values.yaml
```

To list everything that is firing:

```bash
amtool alert query
```

## Run a backup now

```bash
JOB=backup-$(date +%Y%m%d-%H%M)
kubectl -n shopops create job --from=cronjob/db-backup "$JOB"
kubectl -n shopops wait --for=condition=complete "job/$JOB" --timeout=300s
kubectl -n shopops logs "job/$JOB"
```

The log says `Backup written: /backups/shopops-....dump` and lists the dumps on the volume. A backup started by hand counts for `ShopOpsBackupMissing` too.

Not after data loss: only the newest 7 dumps are kept, so every new dump of the damaged data pushes the oldest good one off the volume. [Restore](#restore-the-live-database) first.

## Test a restore

The suspended `db-restore-test` CronJob restores the newest dump into a scratch database and compares row counts with the live one:

```bash
JOB=restore-test-$(date +%Y%m%d-%H%M)
kubectl -n shopops create job --from=cronjob/db-restore-test "$JOB"
sleep 5; kubectl -n shopops logs -f "job/$JOB"
```

It should end with `RESTORE TEST PASSED`. If the data changed after the newest backup, the counts differ and the test fails, which is expected. Take a fresh backup first, then test.

## Restore the live database

For data loss, for example products deleted by mistake. It replaces the live data with a dump, so everything written after that dump is lost. A database that is merely down needs no restore: see [ShopOpsDatabaseDown](#shopopsdatabasedown).

**1. Stop the API**, so nothing writes during the restore, and silence its alert for the planned downtime:

```bash
SILENCE=$(amtool silence add alertname=ShopOpsApiUnavailable --duration=30m --comment="database restore")
kubectl -n shopops scale deployment api --replicas=0
kubectl -n shopops wait --for=delete pod -l app=api --timeout=60s
```

**2. Choose the dump.** The restore takes the newest dump. If the newest one is from before the data was lost, skip this step. Otherwise list the dumps on the volume; the backup jobs' logs show them, newest last:

```bash
kubectl -n shopops logs -l app=db-backup --tail=9 --prefix
```

Then put the name of the dump you want in place of `CHANGE-ME.dump`, and run:

```bash
kubectl -n shopops create configmap db-restore-file --from-literal=BACKUP_FILE=CHANGE-ME.dump
```

`CHANGE-ME.dump` does not exist on purpose: run unchanged, the restore stops with `Dump not found` and changes nothing. On the game day an earlier version of this page had a real file name here; it was run unchanged and quietly restored an older dump than intended.

**3. Restore:**

```bash
JOB=restore-$(date +%Y%m%d-%H%M)
kubectl -n shopops create job --from=cronjob/db-restore "$JOB"
sleep 5; kubectl -n shopops logs -f "job/$JOB"
```

The log names the dump, shows the number of products before and after, and ends with `RESTORE DONE`. Check that the dump it names is the one you meant. The restore runs as one transaction: if it fails, the database stays exactly as it was. It also refuses to start while anything is still connected to the database.

If it stops with `Dump not found`, remove the ConfigMap and the failed job, then repeat steps 2 and 3:

```bash
kubectl -n shopops delete configmap db-restore-file
kubectl -n shopops delete job "$JOB"
```

**4. Start the API again** and end the silence:

```bash
kubectl -n shopops scale deployment api --replicas=2
kubectl -n shopops rollout status deployment api
amtool silence expire "$SILENCE"
kubectl -n shopops delete configmap db-restore-file --ignore-not-found
```

Open the shop and check the products. The last line matters: a ConfigMap left behind would make the next restore take that old dump again.

On the game day this procedure took 2½ minutes, from step 1 until the shop was back with its data ([experiment 4](game-days/2026-12-05.md#experiment-4-restore-after-data-loss)).

## After the laptop wakes up or restarts

The cluster runs inside Docker Desktop's virtual machine. That machine is frozen while the Mac sleeps, so the cluster pauses with it. After a restart, Docker Desktop only starts by itself if "Start Docker Desktop when you sign in" is on.

```bash
k3d cluster list
kubectl get nodes
kubectl get pods -A | grep -v -e Running -e Completed
```

`k3d cluster list` should show `shopops` with `1/1` servers; if it shows `0/1`, run `k3d cluster start shopops`. Repeat the last command until only its header line is left.

- **`connection refused` from kubectl:** the cluster is not running. Start Docker Desktop.
- **In the first few minutes:** pods show `Unknown`, `ContainerCreating` or `Pending`, and cert-manager and svclb-traefik restart. They settle by themselves within 2–5 minutes.
- **The backup:** a run missed during a restart starts as soon as the cluster is back. After plain sleep it can wait for days, and its alert usually reaches Slack only once the laptop has been awake for about 10 minutes (see **Alerts** below). So after a long sleep, look yourself:
  ```bash
  kubectl -n shopops get cronjob db-backup
  ```
  If `LAST SCHEDULE` is more than a day ago (for example `25h` or `2d1h`), a slot was missed: [poke the CronJob](#shopopsbackuplate).
- **Argo CD:** `Synced Degraded` for about 15 seconds after the laptop slept for more than an hour is expected. The autoscaler's access token ran out during the sleep, so its first request is refused (`FailedGetScale`, message `Unauthorized`). It then fetches a new token, and its next round 15 seconds later works ([details](game-days/2026-12-05.md#after-the-game-day-argo-cd-said-degraded)). If `Degraded` lasts longer, ask Argo CD which resource caused it:
  ```bash
  kubectl -n argocd get application shopops -o jsonpath='{.status.health.status}  {.status.health.message}{"\n"}'
  ```
  The message names the resource, for example `Caused by autoscaling/HorizontalPodAutoscaler:shopops/api`. Argo CD 3 no longer stores each resource's health in the Application, so `.status.resources` cannot tell you.
- **Port-forwards** (Grafana and the rest) do not survive; start them again.
- **Alerts:** a ShopOps alert in the first minutes after waking usually means pods are still starting, so wait 2–5 minutes. Sleep itself no longer pages: the rules are false when their data is hours old. Before chart 0.8.1 the API alert fired after sleep ([the 05:07 alert](game-days/2026-12-05.md#the-0507-alert)). The same rule has a cost: a problem that begins while the laptop sleeps, like a missed backup, usually pages only about 10 minutes after the laptop is opened. An alert must stay true for its `for:` time, and after every sleep its data is too old to count, so the wait starts again.

## Silence alerts during planned work

A silence stops notifications for matching alerts without changing any rule. This is useful during a game day or maintenance.

```bash
SILENCE=$(amtool silence add alertname=ShopOpsApiUnavailable --duration=30m --comment="planned work")
amtool silence query
amtool silence expire "$SILENCE"
```

The first line keeps the new silence's ID in `SILENCE`. Without the last line the silence ends by itself after 30 minutes.

## Send a test alert

```bash
amtool alert add alertname=ShopOpsTest namespace=shopops severity=warning \
  --annotation='summary="Test alert from the runbook"'
```

A red FIRING message appears in #alerts within about 30 seconds, and a green RESOLVED message about 5 minutes later.

## Cloud week

During the [cloud week](cloud-week.md) the same chart also runs on one EC2 instance, `shopops-cloud`, at `https://shopops-zaid.duckdns.org`. Its alerts arrive in the same Slack channel and start with `[cloud]`. There is no SSH: the way in is AWS Session Manager, which needs its plugin on the Mac (`brew install --cask session-manager-plugin`). Commands for the Mac run from the repository root; commands for the instance run in a Session Manager shell.

### Launch day

The [steps](cloud-week.md#steps) in commands. Secrets are typed at a prompt that does not echo, never pasted into a command, and never in a screenshot.

**Before the day.** The Session Manager plugin works if this prints a version:

```bash
session-manager-plugin --version
```

The cloud pulls the app's images from GHCR without a login, so the packages must be public. Both lines must end in `200`; otherwise make the package public on GitHub (its page → Package settings → Change visibility):

```bash
TAG=$(grep -oE '[0-9a-f]{40}' k8s/helm/shopops/values-cloud.yaml | head -n 1)
for s in api web; do
  T=$(curl -s "https://ghcr.io/token?scope=repository:zaidmuzaffar/shopops-$s:pull" | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')
  curl -sI -o /dev/null -w "shopops-$s %{http_code}\n" -H "Authorization: Bearer $T" -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json" "https://ghcr.io/v2/zaidmuzaffar/shopops-$s/manifests/$TAG"
done
```

**1. Create the instance.** The week ends seven days from now:

```bash
cd infra/cloud-week
B=$(terraform -chdir=.. output -raw state_bucket)
printf 'state_bucket = "%s"\nweek_ends_at = "%s"\n' "$B" "$(date -u -v+7d +%Y-%m-%dT%H:%M:%SZ)" > terraform.tfvars
terraform init -backend-config="bucket=$B"
terraform plan -out=cloud-week.tfplan
```

The plan must end with `11 to add, 0 to change, 0 to destroy` ([how to read it](../infra/cloud-week/README.md#plan-read-apply)). Then:

```bash
date -u
terraform apply cloud-week.tfplan
cd ../..
```

The time `date -u` printed is T0.

**2. Save the DuckDNS token**, right after the apply. Run this line on its own, then paste the token from the DuckDNS page at the prompt and press Return. Nothing shows while you paste:

```bash
read -rs "TOKEN?DuckDNS token: "
```

A `read` pasted together with the lines after it can take the next line as its answer, so every prompt on this page has a block of its own. Then send the token to AWS. It goes through stdin, so it is never in a process list or the shell history:

```bash
printf '%s' "$TOKEN" | aws ssm put-parameter --name /shopops/cloud-week/duckdns-token --type SecureString --overwrite --value file:///dev/stdin > /dev/null
unset TOKEN
```

Within a minute the DuckDNS page shows the instance's IP, the same as `terraform -chdir=infra/cloud-week output -raw public_ip`.

**3. [Follow the first boot](#follow-the-first-boot)** until `First boot done`.

**4. Seal the secrets for the cloud's key.** The first boot saved the key's public half in Parameter Store. The new database password goes straight from `openssl` into `kubeseal`, so nobody ever sees it. The Slack webhook is the laptop's:

```bash
aws ssm get-parameter --name /shopops/cloud-week/sealing-key/tls.crt --with-decryption --query Parameter.Value --output text > /tmp/shopops-cloud.crt
git switch main && git pull --ff-only && git switch -c cloud-week-sealed
DB=$(openssl rand -hex 24 | tr -d '\n' | kubeseal --raw --cert /tmp/shopops-cloud.crt --namespace shopops --name shopops-db)
```

On its own, then paste the webhook URL at the prompt:

```bash
read -rs "SLACK_URL?Slack webhook URL: "
```

Then:

```bash
SLACK=$(printf '%s' "$SLACK_URL" | kubeseal --raw --cert /tmp/shopops-cloud.crt --namespace shopops --name shopops-slack)
unset SLACK_URL
sed -i '' -e "s|sealedPassword: \"\"|sealedPassword: \"$DB\"|" -e "s|sealedWebhookURL: \"\"|sealedWebhookURL: \"$SLACK\"|" k8s/helm/shopops/values-cloud.yaml
bash k8s/helm/shopops/tests/render-test.sh && git diff --stat
```

Then commit, open the PR and merge it once CI is green:

```bash
git add -u && git commit -m "Cloud week: secrets sealed for the cloud cluster" && git push -u origin cloud-week-sealed && gh pr create --fill && sleep 20 && gh pr checks --watch && gh pr merge --merge --delete-branch && git switch main && git pull --ff-only
```

Argo CD syncs within 3 minutes. On the instance, `sudo kubectl -n shopops get pods` then shows the database and the API ready.

**5. The real certificate.** On the instance, wait until the staging certificate shows `READY True`:

```bash
sudo kubectl -n shopops get certificate
```

On the Mac, switch to production:

```bash
git switch main && git pull --ff-only && git switch -c cloud-week-certificate && sed -i '' 's/environment: staging /environment: production /' k8s/helm/shopops/values-cloud.yaml && git add -u && git commit -m "Cloud week: real certificate" && git push -u origin cloud-week-certificate && gh pr create --fill && sleep 20 && gh pr checks --watch && gh pr merge --merge --delete-branch && git switch main && git pull --ff-only
```

cert-manager keeps the staging certificate until it is asked again. On the instance, once the Issuer shows the production URL (Argo CD syncs within 3 minutes), delete it:

```bash
sudo kubectl -n shopops get issuer letsencrypt -o jsonpath='{.spec.acme.server}{"\n"}'
sudo kubectl -n shopops delete secret shopops-tls
```

When `sudo kubectl -n shopops get certificate` shows `READY True` again, on the Mac:

```bash
curl -fsS -o /dev/null -w '%{http_code}\n' https://shopops-zaid.duckdns.org/readyz
```

`200` without `-k` means browsers trust the certificate. This time is T_ready.

**6. Turn on the uptime checks:**

```bash
gh variable set SHOP_URL --body https://shopops-zaid.duckdns.org
gh workflow enable uptime.yml
gh workflow run uptime.yml
```

A minute later `gh run list --workflow uptime.yml --limit 1` shows it green.

**7. Record** T0, T_ready and every step that needed a hand in the [results](cloud-week.md#results).

### Open a shell on the instance

```bash
ID=$(terraform -chdir=infra/cloud-week output -raw instance_id)
aws ssm start-session --target "$ID"
```

The prompt shows where you are: `$` on the instance, while the Mac's ends in `%`. On the instance every command needs `sudo`, and `kubectl` works as on the laptop: `sudo kubectl get pods -A`. On the Mac, `kubectl` reaches the laptop's cluster, not this one. `exit` closes the session. A session opened before a [rebuild](#rebuild-the-server) stops working; open a new one.

### Follow the first boot

On the instance:

```bash
sudo tail -n 40 -f /var/log/shopops-first-boot.log
```

It ends with `First boot done in ...`, and `/var/lib/shopops/first-boot.done` then holds the start, the end and the seconds it took. If it stopped with an error, the last lines name the step. Fix the cause in Git, then [rebuild the server](#rebuild-the-server).

Whether DuckDNS follows the instance's IP:

```bash
sudo journalctl -u shopops-duckdns --no-pager -n 20
```

`now points at` means it does. `The DuckDNS token is not saved in Parameter Store yet` means the launch step that saves the token has not run yet; the service tries again every 30 seconds.

### Open Argo CD or Grafana

They are not public. Forward a port, in two terminals. On the instance:

```bash
sudo kubectl -n argocd port-forward svc/argocd-server 8080:443
```

On the Mac:

```bash
ID=$(terraform -chdir=infra/cloud-week output -raw instance_id)
aws ssm start-session --target "$ID" --document-name AWS-StartPortForwardingSession --parameters '{"portNumber":["8080"],"localPortNumber":["8080"]}'
```

Then open https://localhost:8080; the certificate warning is expected. The user is `admin`, and the password comes from a second shell on the instance (never in a screenshot):

```bash
sudo kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
```

For Grafana, forward `svc/monitoring-grafana 3000:80` and use port 3000 in both commands. Its password:

```bash
sudo kubectl -n monitoring get secret monitoring-grafana -o jsonpath='{.data.admin-password}' | base64 -d; echo
```

### Rebuild the server

This is also the week's recovery test. The instance, its disk and its IP are replaced; everything else comes back from Git and Parameter Store, and the data from S3. On the Mac:

```bash
date -u
terraform -chdir=infra/cloud-week apply -replace=aws_instance.k3s
```

Terraform shows its plan and asks for `yes`: the plan must end with `1 to add, 0 to change, 1 to destroy`, and only `aws_instance.k3s` may be replaced. The new instance starts from the newest Ubuntu 24.04 image, so its `ami` changes too. The first boot then runs again ([follow it](#follow-the-first-boot)), DuckDNS moves to the new IP, the saved Sealed Secrets key opens the sealed values in Git, and cert-manager gets a new certificate. On the Mac, this waits until the shop answers over HTTPS and prints the time:

```bash
until curl -fsS -o /dev/null https://shopops-zaid.duckdns.org/readyz 2>/dev/null; do sleep 15; done; date -u
```

The database starts empty: [restore it from S3](#restore-from-s3).

Each rebuild asks Let's Encrypt for a new certificate for the same name, and Let's Encrypt issues at most 5 of those in 7 days ([rate limits](https://letsencrypt.org/docs/rate-limits/)). Launch day and the drill used 2.

### Restore from S3

Every hour the instance copies new dumps to S3. On a rebuilt server the `db-backups` volume does not exist at first: k3s's `local-path` storage creates a volume only when a pod mounts it, and the backup job does not run until 08:00 UTC. So once the shop answers over HTTPS, on the instance, start a pod that only mounts it:

```bash
sudo kubectl -n shopops apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: bind-db-backups
spec:
  restartPolicy: Never
  containers:
    - name: bind
      image: postgres:16-alpine
      command: ["ls", "-l", "/backups"]
      volumeMounts:
        - name: backups
          mountPath: /backups
  volumes:
    - name: backups
      persistentVolumeClaim:
        claimName: db-backups
EOF
```

The shell prints `> ` for every pasted line; that is harmless. When `sudo kubectl -n shopops get pvc db-backups` shows `Bound`, a few seconds later, copy the dumps back. It lists them:

```bash
sudo shopops-fetch-backups
```

Then restore the newest one. These are the steps of [Restore the live database](#restore-the-live-database), with `sudo` and without the silence, because the instance has no `amtool`. Stop the API:

```bash
sudo kubectl -n shopops scale deployment api --replicas=0
sudo kubectl -n shopops wait --for=delete pod -l app=api --timeout=60s
```

Restore. For an older dump, first create `db-restore-file` as in step 2 of [Restore the live database](#restore-the-live-database). The log names the dump, shows the number of products before and after, and ends with `RESTORE DONE`:

```bash
JOB=restore-$(date +%Y%m%d-%H%M)
sudo kubectl -n shopops create job --from=cronjob/db-restore "$JOB"
sleep 10; sudo kubectl -n shopops logs -f "job/$JOB"
```

Start the API again and clean up:

```bash
sudo kubectl -n shopops scale deployment api --replicas=2
sudo kubectl -n shopops rollout status deployment api
sudo kubectl -n shopops delete pod bind-db-backups
sudo kubectl -n shopops delete configmap db-restore-file --ignore-not-found
```

Everything written after the dump is lost. If the API stays down for more than about 3 minutes, `ShopOpsApiUnavailable` reaches Slack and resolves once the API is back. In the drill on 19 December these steps took 6½ minutes, and the whole recovery 12 min 55 s ([results](cloud-week.md#results)).

### At the end of the week

The instance stops itself at the time set in `week_ends_at`. Then, on the Mac:

```bash
terraform -chdir=infra/cloud-week destroy
aws ssm describe-parameters --parameter-filters "Key=Name,Option=BeginsWith,Values=/shopops/cloud-week" --query 'Parameters[].Name'
```

`destroy` asks for `yes`, and the second command must print `[]`. Then run the region scan from the [cost report](cost-report.md#checking-it-again), point the DuckDNS name back at `127.0.0.1` on duckdns.org, and stop the uptime check. Keep the name: a deleted one can be taken by anyone, and this repository links to it.

```bash
gh workflow disable uptime.yml
gh variable delete SHOP_URL
```

`destroy` also deletes the cloud's Sealed Secrets key, so the sealed values in `values-cloud.yaml` can never be opened again. Before another week, set `sealedPassword` and `sealedWebhookURL` there back to `""` and `environment` to `staging`, as they are now.
