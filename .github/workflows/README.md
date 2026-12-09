# Workflows

- `ci.yml`: Phase 2 — CI pipeline (tests, build, Trivy scan, push to GHCR), plus the cloud week checks (scripts, chart render, Terraform tests).
- `uptime.yml`: the cloud week — checks the shop over HTTPS every 15 minutes while the week runs; disabled outside it.
