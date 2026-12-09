# `release-candidate-node-python.yml`

> Status: active reusable workflow
>
> Last updated: 2026-12-10 · [Workflow source](../../.github/workflows/release-candidate-node-python.yml)

Reusable Release Candidate workflow for a service with:

- optional Python backend test shards
- PostgreSQL migration / schema drift check
- Node frontend checks
- service-owned release artifact build command

## Jobs

| Job | Purpose |
|---|---|
| `backend-full-tests` | Optionally run full backend test shards from `backend_shards_json`. |
| `backend-migration` | Run the PostgreSQL migration and schema drift check unless `skip_backend_migration` is set. |
| `frontend-checks` | Run the service's frontend script unless `skip_frontend_checks` is set. |
| `build-release` | Build and upload once migration and frontend checks pass or the caller explicitly skips them. Full test shards can run in parallel. |
| `notify-telegram` | Report the final status according to `telegram_notify_on`. |

`run_backend_full_tests` defaults to `true` for backward compatibility. Service
wrappers that run automatically on protected `main` pushes can set it to
`false` after PR CI owns full backend testing. When full shards are enabled,
`build-release` intentionally does not wait for `backend-full-tests`. The
overall Release Candidate run is still unsuccessful if any full-test shard
fails, so consumers must only deploy artifacts from successful Release
Candidate runs. For a caller-supplied run ID, follow the workflow and branch
checks in the [release run selection contract](../service-contract.md#release-run-selection).

`skip_backend_migration` and `skip_frontend_checks` are available from
`v0.12.0`. Each defaults to `false` and skips its corresponding job when set
to `true`. Set one only when the caller has proof that the exact tree of the
commit already passed the same or a broader check, for example in pull
request CI on a merge commit whose tree equals the tested one; when in doubt,
leave it `false`. `build-release` runs only when each check job succeeded or
was skipped because its input asked for it; a failed, cancelled or
unrequested skip of either builds nothing. The Telegram status leaves out a
job its input skipped, as it does for `backend-full-tests`.

## Inputs

| Input | Required | Default |
|---|---:|---|
| `service_name` | yes | |
| `python_version` | yes | |
| `node_version` | yes | |
| `backend_dependency_file` | yes | |
| `frontend_lockfile` | yes | |
| `run_backend_full_tests` | no | `true` |
| `backend_shards_json` | yes | |
| `skip_backend_migration` | no | `false` |
| `skip_frontend_checks` | no | `false` |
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
- `<service_name>-backend-full-<shard>-pytest-report` when `run_backend_full_tests` is true (`PYTEST_JUNIT_XML`)

## Wrapper Example

```yaml
jobs:
  release-candidate:
    uses: wanth1997/cicd-workflow/.github/workflows/release-candidate-node-python.yml@v0.13.0
    with:
      service_name: ppclub
      python_version: "3.11"
      node_version: "24"
      backend_dependency_file: backend/requirements.txt
      frontend_lockfile: frontend/package-lock.json
      run_backend_full_tests: false
      backend_shards_json: >
        [
          {"shard":"rest","suite":"full-rest","report":"backend-full-rest-pytest.xml"}
        ]
      backend_ci_command: ./ops/ci-cd/scripts/run-backend-ci.sh
      migration_check_command: ./ops/ci-cd/scripts/run-backend-migration-check.sh
      frontend_ci_command: ./ops/ci-cd/scripts/run-frontend-ci.sh
      build_release_command: ./ops/ci-cd/build-release.sh
      release_artifact_prefix: ppclub-release-
      telegram_chat_id: ${{ vars.TELEGRAM_CHAT_ID }}
      telegram_notify_on: failure
    secrets:
      telegram_bot_token: ${{ secrets.TELEGRAM_BOT_TOKEN }}
```
