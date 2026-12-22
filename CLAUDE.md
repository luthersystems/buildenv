# CLAUDE.md

Guidance for coding agents working in **buildenv** — the common build and run
containers for Luther applications. Shared with Codex via the `AGENTS.md`
symlink. Global agent rules come from your client.

**Also read:** [README.md](README.md) → "Image security policies" for the
grade-A model and the two-tier CI gate.

## What this repo is

A set of multi-arch Docker images (in `images/`) published to Docker Hub under
`luthersystems/<image>`. Downstream repos pin a release via `BUILDENV_TAG` and
consume these as `docker run` tools or as `FROM` bases in multi-stage builds.

| Image | Role |
|---|---|
| `build-api`, `build-go`, `build-go-alpine`, `build-godynamic` | Go build/test/lint toolchains |
| `build-js`, `build-java`, `build-e2e`, `build-swaggercodegen` | JS / Java / e2e / codegen toolchains |
| `nginx-frontend` | Static frontend serving base |
| `service-base-alpine` | Minimal **prod runtime** base (runs as `nobody`) |
| `build-harden` | The hardening kit (scripts and policy data, FROM scratch) that every image, here and in other repos, bind-mounts and runs last (exempt from grade A) |
| `awscli`, `dind`, `fabric-tools` | Upstream `amazon/aws-cli`, `docker:dind` and `hyperledger/fabric-tools` with only the build-harden kit run, for the mars Fabric charts and the fabric-snapshot-archiver base (exempt from grade A) |
| `fabric-baseos`, `fabric-ccenv` | Upstream `hyperledger/fabric-baseos` (2.2, 2.4) and `hyperledger/fabric-ccenv` (2.2, 2.4, 2.5, 3.1) with only the build-harden kit run, one tag per Fabric minor, for Docker chaincode peers (exempt from grade A; make targets `fabric-baseos-2.2` and so on) |

## Build & test

```bash
# Build locally (single arch, loaded into the local daemon)
cd images && make PLATFORMS=$(../scripts/local_platform.sh) DOCKER_BUILDX_OPTS=--load <image>

# Build one image for an explicit platform
cd images && make PLATFORMS=linux/amd64 DOCKER_BUILDX_OPTS=--load build-go-alpine
```

There is no image unit-test suite; correctness is "the image builds multi-arch
and passes the Docker Scout gate." The automation logic in `scripts/*.cjs` has
`node:test` unit tests (`make test-scripts`, CI job `script-tests`). A PR that
changes only docs (`*.md`, `docs/`, `.claude/`) skips the image builds and CVE
scans: those jobs still report their check names but skip their steps
(`scripts/ci-changes.sh`; any other path, an error or a merge group runs them
all). The ruleset on `main` requires the gate job `CI (all required checks)`
(`ci-all` in build.yml), which fails when any job in the workflow failed, was
cancelled or was skipped; `scripts/test-ci-changes.sh` fails when a new job is
missing from its `needs`. Releases
happen on `v*` tag push (publish.yml) — created via the GitHub release UI.

## Versions are centralized — change them in ONE place

**All tool/base versions live in [`common.config.mk`](common.config.mk)** (Go,
Alpine, golangci-lint, buf, go-swagger, git-lfs, aws/az CLI, node, …). The
Dockerfiles take them as `ARG`s; the Makefile passes the central value at build.
Dockerfile `ARG <X>=<default>` lines are fallbacks only — when you bump a
version, bump `common.config.mk`, and update the matching `ARG` default if it
drifts (CI builds use the central value regardless; `make check-arg-defaults`,
run in CI, fails on a default that differs from `common.config.mk`).

**Go module security pins** (the transitive modules the from-source Go tools
`go get` at patched versions: x/net, x/crypto, grpc, …) live there too, one
`GO_PIN_*` per module with the CVEs it clears. `images/Makefile` passes every
`GO_PIN_*` to every build, so clearing a CVE in a pinned module is a one-line
bump in `common.config.mk` with no Dockerfile edit. `make check-go-pins` (CI)
fails on a literal `module@vX.Y.Z` in a Dockerfile.

## Docker Scout grade-A bill of health

Seven images **must** stay at Docker Scout grade A: `build-api`, `build-go`,
`build-go-alpine`, `build-godynamic`, `build-java`, `nginx-frontend`,
`service-base-alpine`. The wrappers `awscli`, `dind`, `fabric-tools`, `fabric-baseos` and `fabric-ccenv` are **exempt**
(upstream images with only the emSign roots removed; their CVEs are
upstream's). The other three (`build-e2e`, `build-js`,
`build-swaggercodegen`) are **exempt** — each fails only on third-party-bundled,
upstream-frozen CVEs whose vulnerable code is actually in the image's execute
path (azure-cli's vendored crypto, the swagger-codegen JAR's libs, build-e2e's
bundled binaries), so there's no buildenv-side fix and a VEX `not_affected` would
be false; tracked in
[`docs/upstream-cve-backlog.md`](docs/upstream-cve-backlog.md), re-promoted once
the bundled artifact goes clean. `build-godynamic`, `build-java`, `build-api`
and `build-go` stay grade-A
via OpenVEX `not_affected` waivers ([`.github/vex/`](.github/vex/)) for
upstream-frozen findings (build-godynamic: moby CVE-2026-34040, pip's
vendored setuptools, msgpack and urllib3, Alpine py3-pip's vendored certifi, and Alpine sqlite CVE-2026-119586 (fix backported to 3.24, Scout lags); build-java: Maven's guava;
build-api and build-go: Debian openssh-client's sshd-only KEV CVE-2026-123158;
the four Alpine images, build-godynamic included: busybox CVE-2026-140044 and CVE-2026-124747,
whose fix Alpine backported to 3.24 but Scout does not yet recognize;
nginx-frontend: Alpine libxslt CVE-2025-7424, whose xslt module nginx never
loads), each
listed in the backlog with its drop trigger. The PR gate
([`scripts/scout-cve-gate.sh`](scripts/scout-cve-gate.sh)) lists fixable C/H
findings and drops VEX-waived ones, fail-closed (Scout's own `cves --exit-code`
can't honor VEX). Each waiver needs a live entry in
[`.github/vex-ttl.json`](.github/vex-ttl.json) (default 90 days, at most 120,
checked by `make vex-ttl-check`); publish attaches only live waivers
(`scripts/vex-live.sh`). A fixable CVE whose fix no upstream release ships gets
a VEX waiver PR with a TTL by default (`/scout-fix`). The
required + exempt sets are the single source of truth in
[`.github/scout-required-images.json`](.github/scout-required-images.json), gated
in CI four ways:

| When | Workflow | Gate |
|---|---|---|
| every PR | `build.yml` → `cve-scan` + `non-root-audit` | fixable CRITICAL/HIGH CVEs (required set); non-root audit across **all** images — hard-fails only if a required image regresses to root, reports the rest |
| release (tag) | `publish.yml` → `scout-grade` | `scripts/scout-grade.sh` on the pushed image (grade rules, below) + attestations. **Hard for human-cut releases; report-only for automation's interim patch releases** (`release-meta` detects `claude[bot]`) |
| daily cron | `scout-drift.yml` | re-scan published `:latest`; open/refresh a `scout-drift` issue on drift, auto-close on recovery, and **escalate the remediation SLA** |
| publish failed | `publish-recovery.yml` | a failed `v*` publish is **re-run once**, then escalated onto the open `scout-drift` issue + Slack. **Cutting a release is not remediating** — v0.1.12's publish died on a transient Docker Hub timeout and `:latest` served the vulnerable build for 3 days while the issue read "Remediated" (#107 → #109) |

**Remediation SLA (customer — [`.github/scout-sla.json`](.github/scout-sla.json)):**
fixable **Critical → published fix within 15 days**, fixable **High → 30 days**;
unfixable CVEs are exempt ("where fixes are available") but kept on the latest
patches. The daily drift watch labels the issue (`sla:critical`/`sla:high`) and
escalates (`sla:at-risk`/`sla:breached` + comment, reds the run on breach) as the
deadline nears. The autonomous loop ships rebuild-fixable improvements
**immediately** as patch releases — even while a deeper fix is still in review —
and auto-ships a merged source fix on the next daily cycle, so the binding
constraint is human PR-review latency, not release cadence.

**Docker Hub login (OIDC only — no stored Docker Hub credential):** every CI
login uses Docker Hub OIDC through `docker/login-action` (job needs
`permissions: id-token: write`), as the org `luthersystems`, with the Docker
Home OIDC connection ID `c5a3b4b1-e0dc-4f63-88f4-d71cc0442085` (not a secret;
the same connection as substrate, with buildenv rulesets) set as the default
of the login actions and `scripts/dockerhub-oidc-login.sh`. No repo variable
or secret. Two actions, same pattern as luthersystems/substrate:

| Action | Used for | When it cannot log in |
|---|---|---|
| `.github/actions/configure-dockerhub` | any push (publish.yml) and any Docker Scout command (Scout has no anonymous mode) | **fails the job** (no id-token, 3 failed attempts) — a release never silently skips a push |
| `.github/actions/ci-dockerhub-login` | PR image builds (pull public images only) | warns and pulls anonymously (fork PRs get no id-token) |

**Token lifetime:** the OIDC Docker Hub token lives at most 3600 s with **no
refresh**, and a stale one fails even public pulls with 401. So log in right
before Docker work, add a "Refresh Docker Hub login" step before each later
long Docker step, and keep each Docker step (or a job whose login sits inside
the `build-docker-images` composite) at `timeout-minutes: 60` or less. The one
step that outlives a token, the scout-autofix agent (120 min), re-logs in with
`scripts/dockerhub-oidc-login.sh`. Never add `DOCKERHUB_TOKEN` back.

**Slack alerting (SLA lifecycle → #alerts):** every SLA transition (drift
detected, clock started, at-risk, breached + daily countdown, recovery,
watch-errored) and every automation-authored review request (fix PR /
needs-human issue / interim release) posts to the Slack #alerts channel.
Transport is `scripts/slack-alert.sh`: it signs in to AWS with the job's OIDC
token and publishes to an SNS topic that AWS Chatbot posts (no stored secret;
the job needs `id-token: write`; delivery is best-effort and never fails a
watch — the GitHub issue + labels stay the durable SLA record). Drift/SLA
alerts are emitted inline by `scout-drift.yml` (its issue is created with the
default `GITHUB_TOKEN`, whose events can't trigger workflows); Claude-App-
authored events go through `slack-alerts.yml`. Verify wiring with
`make slack-test`.

**CI computes the grade itself — never call `docker scout policy` in CI
(#150).** `docker scout policy` and Scout repo enrollment are org-level Scout
API calls; the OIDC login has no Scout scope (nor does an org access token), so
they return 403. Image-level `docker scout cves` and registry reads work, so
[`scripts/scout-grade.sh`](scripts/scout-grade.sh) checks each Scout
health-score rule on a pushed image: fixable C/H and CISA KEV CVEs (VEX-aware,
via `scout-cve-gate.sh`), non-root user and SBOM + provenance on every
platform, no AGPL package in the SBOM (list:
[`.github/scout-policy/policy-config.json`](.github/scout-policy/policy-config.json)),
and outdated base images (report only). It fails closed. The drift watch and
`publish.yml` → `scout-grade` call it; `docker/scout-action` `quickview` adds a
report-only CVE overview to the run summary. `make test-scout-grade` tests it
with a fake `docker`. The Docker Hub grade is Scout's own and is unchanged, so
keep the dashboard policy set and `policy-config.json` in step.
`scripts/scout-setup.sh` (`make scout-setup` / `make scout-check`) still
reconciles Scout repo enrollment, but it needs a human `docker login`; CI no
longer runs it.

**When a Scout finding (CVE or policy) needs fixing, follow the `/scout-fix`
skill — it captures exactly how #71/#72, #74, #76, #77, #78 were resolved, plus
the strictly-better republish (section F) and the SLA.** Verify with
`/verify-scout` before opening a PR.

## Critical rules

1. **Never push to `main`; never self-merge.** Branch, PR, human review. `main`
   is protected: the strict-image gates are required checks and a human approving
   review is required, so **automation (the upkeep agent) opens PRs but a human
   merges them** — the bot runs as a GitHub App with no bypass. **Releases:**
   automation may **auto-cut _patch_ releases** that rebuild current `main` into a
   strictly-better published image (a fresh base/OS refresh, or a fix already merged
   via a reviewed PR) — `scripts/next-patch-version.sh` keeps it patch-only, nobody
   pins `:latest` (consumers pin `BUILDENV_TAG=vX.Y.Z`), and these interim releases
   ride a **report-only** grade gate (`publish.yml` `release-meta` detects
   `claude[bot]`) with the daily drift watch + SLA escalation as the enforcement.
   **Human-cut releases stay hard grade-A; minor/major, and any UNREVIEWED source
   change, stay human.** Required checks and why:
   [docs/BRANCH_PROTECTION.md](docs/BRANCH_PROTECTION.md).
2. **Pin, don't float, security-driven dep bumps in from-source tool builds.**
   The `GO_PIN_*` transitive pins in `common.config.mk` exist to clear specific
   CVEs; keep them explicit and annotated there. See `/scout-fix`.
3. **Keep published-image changes non-breaking.** Regular security upkeep is
   version bumps that don't change an image's runtime contract. Changing a
   published image's default `USER`, entrypoint, or base ABI can break downstream
   `FROM`/`docker run` consumers — that's a coordinated breaking release (the #78
   non-root migration was the last one), not routine maintenance. Prefer the
   minimal patch/minor bump; escalate a major/contract-changing bump for review.
4. **Pin GitHub Actions to SHAs** (Dependabot `actions` group keeps them current).
5. **Keep logic out of workflow YAML.** Non-trivial logic goes in `scripts/`
   (`*.sh`, or `*.cjs` loaded by `actions/github-script` via
   `require('./scripts/<name>.cjs')`) where it can be linted, unit-tested, and
   run standalone; workflow steps stay thin shims. Operator-relevant scripts
   also get a root `Makefile` target (e.g. `make slack-test`). Precedents:
   `scripts/scout-cve-gate.sh`, `scripts/scout-drift-sla.cjs`,
   `scripts/slack-alert.sh`.
6. **Every image runs the build-harden kit last in its final stage**
   (`RUN --mount=type=bind,source=harden,target=/harden sh /harden/harden.sh`;
   `make check-harden`, and CI checks each built image with
   `images/harden/check/image.sh`). A new image or a new package step goes
   before it. A new policy is a module in `images/harden/modules/` plus its
   data in `images/harden/policy/`; a new bad CA is a line in
   `policy/ca-distrust.list`. See README "Hardening (build-harden)" and
   `images/harden/README.md`.

## Skills

Prescriptive SOPs in `.claude/skills/<name>/SKILL.md`. Scan this table at the
start of a task and follow the matching skill exactly.

| Skill | When to use |
|---|---|
| `/scout-fix` | A Docker Scout CVE or policy finding on a build image needs fixing (CI gate red, drift issue, or a customer report) |
| `/verify-scout` | Before opening a PR that touches an image — confirm the grade-A images are still clean locally |
