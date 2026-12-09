# Reusable Workflow Service Contract

> Status: active contract
>
> Last updated: 2026-12-10

This document defines what a service repository must provide when it consumes
the reusable workflows in this public repository.

## Contract Principles

Reusable workflows own common CI/CD mechanics:

- checkout
- runtime setup
- dependency cache wiring
- job timeout defaults
- matrix execution
- artifact upload
- GitHub step summaries
- safe defaults that avoid production side effects

Service repositories own application behavior:

- test commands
- build commands
- artifact packaging commands
- migration commands
- health check paths
- environment names
- deploy target roots
- service unit names
- GitHub Environment secrets and variables
- production approval decisions

The [cookbook's script contract](service-onboarding-cookbook.md#service-owned-script-contract)
specifies the environment variables, build outputs, and manifest fields the
workflows read from the service.

## Common Inputs by Family

Each [workflow reference](README.md#reusable-workflows) lists the required
inputs and defaults for that workflow.

### All Reusable Workflows

| Input | Required | Meaning |
|---|---:|---|
| `service_name` | yes | Service identifier used in notifications, backend test report names, and dry-run artifact names. |
| `artifact_retention_days` | no | Uploaded artifact retention in days (default `14`). |
| `telegram_chat_id`, `telegram_notify_on` | no | Configure the [final notification](#telegram-notifications). |

### Python Family (`*-node-python.yml`, `deploy-*-artifact.yml`, `production-preflight-artifact.yml`)

| Input | Applies to | Meaning |
|---|---|---|
| `python_version` | All Python-family workflows | Python version for backend or verification jobs. |
| `backend_dependency_file` | `pr-ci-node-python.yml`, `release-candidate-node-python.yml`, `deploy-dry-run-artifact.yml` | Pip dependency file used for cache and install. |
| `backend_dir` | `pr-ci-node-python.yml` | Required layout input. Backend commands start at the repository root and select their own working directory. |

### Go Family (`*-go-node.yml`)

| Input | Applies to | Meaning |
|---|---|---|
| `go_version_file` | `pr-ci-go-node.yml`, `release-candidate-go-node.yml` | Path to `go.mod` or version file for `actions/setup-go`. |
| `go_dependency_file` | `pr-ci-go-node.yml`, `release-candidate-go-node.yml` | Path to `go.sum` used for Go module cache key. |

Both workflows run `go mod download` from the repository root. The Go
module or workspace must be usable from that directory.

### Node Build Workflows (`pr-ci-*.yml`, `release-candidate-*.yml`, `deploy-dry-run-artifact.yml`)

| Input | Applies to | Meaning |
|---|---|---|
| `node_version` | PR CI, Release Candidate, Deploy Dry Run | Node.js version for frontend jobs. |
| `frontend_lockfile` | PR CI, Release Candidate, Deploy Dry Run | NPM lockfile used for cache. |
| `frontend_dir` | `pr-ci-node-python.yml`, `pr-ci-go-node.yml`, `release-candidate-go-node.yml` | Required layout input. Frontend commands start at the repository root and select their own working directory. |

## Release run selection

Deploy Staging and Production Preflight read artifacts from the caller's
repository. With `release_run_id` empty, they select the latest successful
run of `release_workflow_name` on `release_branch`. With an explicit ID,
they require a `success` conclusion. The caller must verify that the ID
belongs to the intended release workflow and branch before passing it.

The same source check belongs to a caller supplying an explicit
`staging_run_id`. Preflight checks that this run succeeded and looks for its
unexpired proof artifact under the [staging run search limits](reusable-workflows/production-preflight-artifact.md#inputs).

## Staging proof fields

Production Preflight reads seven top-level fields from every
`staging-proof.json`. With `require_remote_staging` enabled it also requires
`remote_deployed`. This example shows all eight fields for a service-produced
remote proof with no smoke check requested.

```json
{
  "release_run_id": "<Release Candidate run ID>",
  "workflow_run_id": "<Deploy Staging run ID>",
  "release_id": "<manifest release_id>",
  "git_sha": "<manifest git_sha>",
  "alembic_head": "<manifest database.alembic_head>",
  "deploy_target": "remote-ssh",
  "remote_deployed": true,
  "staging_smoke_requested": false
}
```

Copy `release_id`, `git_sha`, and `database.alembic_head` from the release
manifest. The migration revision is `alembic_head` at the root of the proof.
`deploy_target` is either `runner-local` or `remote-ssh`. When
`require_remote_staging` is enabled, preflight requires `remote-ssh` and
the JSON boolean `true` for `remote_deployed`. The summary always reads
`staging_smoke_requested` from the selected proof. Include the JSON boolean
`false` when no smoke check was requested.

## Secret Boundary

Store service secrets with the caller or on its target server. The
[public repository policy](public-repo-policy.md) defines what can be committed here.

## Telegram Notifications

All seven workflows declare one optional caller secret, `telegram_bot_token`.
To enable delivery, pass a repository variable such as `vars.TELEGRAM_CHAT_ID`
to `with.telegram_chat_id` and a caller secret such as `secrets.TELEGRAM_BOT_TOKEN`
to `secrets.telegram_bot_token`. Both values must be present to send a message.

| `telegram_notify_on` | Behavior of the final `notify-telegram` job |
|---|---|
| `failure` (default) | Sends when the reported status is anything other than success, including cancellation. |
| `always` | Sends for every reported status. |
| `never` (since `v0.8.0`) | Skips the job before a runner is allocated. |

The send step runs on `ubuntu-latest` and allows delivery errors. A message
includes the repository, stage, workflow, branch, status, job results,
suggested action, and run URL. It includes the commit title and short SHA
when available. Release Candidate and Deploy Dry Run include the release ID
when available. Staging links the selected release run, and preflight also
links the selected staging run when its ID is available.

## Migration Rule

Move one workflow family at a time. The [cookbook rollout sequence](service-onboarding-cookbook.md#推進順序)
covers branch protection, release verification, and the handoff to the service runbook.

## Current Reusable Workflows

The [workflow index](README.md#reusable-workflows) lists all seven references.
The [pool actions](../README.md#pool-actions) cover runner selection and memory
evidence. Deploy Dry Run, Deploy Staging, and Production Preflight install
on the runner. Only preflight accepts a confirmed production health check.
Remote SSH staging and production deployment remain service-owned.
