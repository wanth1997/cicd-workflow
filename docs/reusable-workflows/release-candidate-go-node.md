# `release-candidate-go-node.yml`

> Status: active reusable workflow
>
> Last updated: 2026-12-10 · [Workflow source](../../.github/workflows/release-candidate-go-node.yml)

Reusable Release Candidate workflow for a service with:

- optional Go backend test shards
- PostgreSQL migration / schema check
- Node frontend checks
- service-owned release artifact build command

## Jobs

| Job | Purpose |
|---|---|
| `backend-full-tests` | Optionally run full Go backend test shards from `backend_shards_json`. |
| `backend-migration` | Run fresh PostgreSQL migration and schema check. |
| `frontend-checks` | Run frontend install / lint / tests / build through a service-owned script. |
| `build-release` | Build and upload the release artifact after migration and frontend checks pass. When backend full shards are enabled, it runs in parallel with them to shorten the Release Candidate critical path. |
| `notify-telegram` | Report the final status according to `telegram_notify_on`. |

`run_backend_full_tests` defaults to `true` for backward compatibility. Service
wrappers that run automatically on protected `main` pushes can set it to
`false` after PR CI owns full backend testing. When full shards are enabled,
`build-release` intentionally does not wait for `backend-full-tests`. The
overall Release Candidate run is still unsuccessful if any full-test shard
fails, so consumers must only deploy artifacts from successful Release
Candidate runs. For a caller-supplied run ID, follow the workflow and branch
checks in the [release run selection contract](../service-contract.md#release-run-selection).

## Inputs

| Input | Required | Default |
|---|---:|---|
| `service_name` | yes | |
| `go_version_file` | yes | |
| `go_dependency_file` | yes | |
| `node_version` | yes | |
| `frontend_dir` | yes | |
| `frontend_lockfile` | yes | |
| `run_backend_full_tests` | no | `true` |
| `backend_shards_json` | yes | |
| `backend_ci_command` | yes | |
| `migration_check_command` | yes | |
| `frontend_ci_command` | yes | |
| `build_release_command` | yes | |
| `release_artifact_prefix` | yes | |
| `postgres_image` | no | `postgres:15` |
| `postgres_db` | no | `app_ci` |
| `postgres_user` | no | `app` |
| `postgres_password` | no | `app` |
| `require_clean` | no | `"1"` |
| `artifact_retention_days` | no | `14` |
| `telegram_chat_id` | no | empty, disables Telegram |
| `telegram_notify_on` | no | `failure` |

<a name="secrets"></a>

## Telegram Notifications

For the optional `telegram_bot_token` secret and delivery rules, see the
[shared notification contract](../service-contract.md#telegram-notifications).

## Output Artifacts

- `<release_artifact_prefix><release_id>` (release directory built by `build_release_command`)
- `<service_name>-backend-full-<shard>-go-test-report` when `run_backend_full_tests` is true (`GO_TEST_JSON`)

## Wrapper Example

```yaml
jobs:
  release-candidate:
    uses: wanth1997/cicd-workflow/.github/workflows/release-candidate-go-node.yml@v0.13.0
    with:
      service_name: zenincome
      go_version_file: go.mod
      go_dependency_file: go.sum
      node_version: "20"
      frontend_dir: web
      frontend_lockfile: web/package-lock.json
      run_backend_full_tests: false
      backend_shards_json: >
        [
          {"shard":"api","suite":"full-api","report":"backend-full-api-go-test.json"}
        ]
      backend_ci_command: ./ops/ci-cd/scripts/run-backend-ci.sh
      migration_check_command: ./ops/ci-cd/scripts/run-backend-migration-check.sh
      frontend_ci_command: ./ops/ci-cd/scripts/run-frontend-ci.sh
      build_release_command: ./ops/ci-cd/build-release.sh
      release_artifact_prefix: zenincome-release-
      telegram_chat_id: ${{ vars.TELEGRAM_CHAT_ID }}
      telegram_notify_on: failure
    secrets:
      telegram_bot_token: ${{ secrets.TELEGRAM_BOT_TOKEN }}
```
