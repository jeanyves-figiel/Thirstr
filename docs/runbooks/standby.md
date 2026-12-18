# Runbook: standby (project paused) — #369

Since **2026-12-18 06:38 UTC** Thirstr is on standby at the owner's request: every service is stopped, nothing is deleted. thirstr.fun, api.thirstr.fun, staging.thirstr.fun and status.thirstr.fun probes are down; the TestFlight build still installs but cannot reach staging.

## What was stopped
| Resource | State |
|---|---|
| Fly `thirstr-api-prod` (2), `thirstr-api-staging` | machines stopped, `services[].autostart=false` (incoming requests no longer wake them) |
| Fly `thirstr-classifier-{prod,staging}` | stopped, `autostart=false` |
| Fly `thirstr-db-{prod,staging}` | stopped after a final full pgBackRest backup (prod `20261218-063521F`, staging `20261218-063524F`) + `pg_switch_wal()` (last WAL archived) + on-demand volume snapshot |
| Fly `thirstr-valkey-{prod,staging}` | stopped (cache only, no volume) |
| Fly `thirstr-bot-staging` | stopped, volume snapshot taken |
| GitHub Actions | every workflow disabled (`disabled_manually`), incl. on-call (*/5), status (*/5), nightly, device matrix (Firebase Test Lab), ZAP, DR drill, PQ TLS, SLO report, deploy-staging, TestFlight, promote-prod, and `ci.yml` after #369's PR merged. Dependabot version updates still open PRs (no CI runs). |
| Amazon SES, Firebase Test Lab | pay per use; nothing calls them while the API and workflows are off |

## What still costs (kept on purpose, data stays recoverable)
- Fly volumes: `thirstr-db-prod` 3 GB, `thirstr-db-staging` 1 GB, `thirstr-bot-staging` 1 GB (billed while they exist, stopped or not) + their daily snapshots (5 d).
- Fly stopped machines: root filesystem storage of the 11 stopped machines.
- Tigris buckets: `thirstr-backups-{prod,staging}` (encrypted pgBackRest), `thirstr-public-{prod,staging}` (photos). Storage only.
- Fly registry images (deploy images).
- Domain thirstr.fun (GoDaddy, yearly), Apple Developer Program (€99/yr), Pushover (one-time), Google Play (one-time). ImprovMX forwarding for hello@thirstr.fun stays (free plan).

Nothing was destroyed. Deleting volumes, buckets, apps or the domain is irreversible and needs the owner's explicit OK.

## Resume
Order matters: data first, then API, then automation.
1. Re-enable workflows: `gh api -X PUT repos/jeanyves-figiel/thirstr/actions/workflows/<file>.yml/enable` for each file in `.github/workflows/` (start with `ci.yml`, `deploy-staging.yml`, `oncall.yml`, `status.yml`).
2. Start DB + Valkey (Machines API, `$FLY_TOKEN`):
   `POST https://api.machines.dev/v1/apps/thirstr-db-<env>/machines/<id>/start`, same for `thirstr-valkey-<env>`. `backup-loop.sh` resumes WAL archive + daily backups on boot.
3. Set `autostart=true` back on API + classifier machines (GET machine, set `config.services[].autostart=true`, `POST /machines/<id>` with `config` + `skip_launch:true`), then `POST …/start` the API machines. Classifier machines start on demand (autostop `suspend`).
4. Start `thirstr-bot-staging`.
5. Check: `staging.thirstr.fun/health`, `api.thirstr.fun/health`, `/admin/health`; push any main commit (or run Deploy staging) to confirm the pipeline; promote-prod only with the owner's OK.
6. Close #369, add a ChangeLog entry.
