# `production-preflight-artifact.yml`

> Status: active reusable workflow for runner-local production preflight
>
> Last updated: 2026-12-10 · [Workflow source](../../.github/workflows/production-preflight-artifact.yml)

Reusable production preflight workflow for proving that a successful Release
Candidate artifact matches a staging proof and can be installed on a GitHub
runner before a real production deploy.

This workflow does not SSH to a server, run migrations, restart services, or
deploy to production.
The caller needs `actions: read` and `contents: read` to retrieve artifacts
and check out its scripts.

## Jobs

| Job | Purpose |
|---|---|
| `production-preflight` | Resolve the release and staging runs, match their artifacts, install the release locally, optionally run a confirmed read-only health check, and upload preflight evidence. |
| `notify-telegram` | Report the final status according to `telegram_notify_on`. |

## Inputs

| Input | Required | Default |
|---|---:|---|
| `service_name` | yes | n/a |
| `python_version` | yes | n/a |
| `release_run_id` | no | Empty selects the latest successful release run. See [automatic selection and caller checks for explicit IDs](../service-contract.md#release-run-selection). |
| `staging_run_id` | no | Empty searches the 20 most recent successful `staging_workflow_name` runs on `release_branch` for an unexpired proof artifact for the selected release. Both automatic and explicit selection check only the first page of each run's artifacts. |
| `release_workflow_name` | no | `Release Candidate` |
| `staging_workflow_name` | no | `Deploy Staging` |
| `release_branch` | no | `master` |
| `release_artifact_pattern` | yes | n/a |
| `staging_proof_artifact_prefix` | no | `staging-deploy-` |
| `preflight_artifact_prefix` | no | `production-preflight-` |
| `release_install_command` | yes | n/a |
| `runner_target_root` | no | `.artifacts/production-preflight-target` |
| `require_remote_staging` | no | `false` |
| `production_base_url` | no | empty |
| `confirm_production_health_check` | no | empty |
| `health_check_command` | no | empty |
| `artifact_retention_days` | no | `14` |
| `telegram_chat_id` | no | empty, disables Telegram |
| `telegram_notify_on` | no | `failure` |

The [reusable staging workflow](deploy-staging-artifact.md) produces runner-local
proof. For a service-produced remote proof, use the [required staging proof fields](../service-contract.md#staging-proof-fields),
including the flag read by the preflight summary.

<a name="secrets"></a>

## Telegram Notifications

For the optional `telegram_bot_token` secret and delivery rules, see the
[shared notification contract](../service-contract.md#telegram-notifications).

## Outputs

The artifact name is `<preflight_artifact_prefix><release_run_id>`.
With the default prefix it is `production-preflight-<release_run_id>`.

The artifact contains:

- preflight target `release-manifest.json`
- preflight target `deploy-audit.json`
- selected staging `staging-proof.json`
- selected staging `deploy-audit.json`

## Safety

- No SSH.
- No migrations.
- No service restart.
- No remote deploy.
- No production URL call unless `production_base_url` is non-empty and
  `confirm_production_health_check` is exactly `CALL_PRODUCTION_HEALTH`.
- Production environment approvals should stay in the consuming service
  wrapper before calling this reusable workflow.

## Example Caller

```yaml
jobs:
  production-gate:
    runs-on: ubuntu-latest
    environment: production
    steps:
      - run: echo "Production environment gate passed."

  production-preflight:
    needs: production-gate
    permissions:
      actions: read
      contents: read
    uses: wanth1997/cicd-workflow/.github/workflows/production-preflight-artifact.yml@v0.13.0
    with:
      service_name: ppclub
      python_version: "3.11"
      release_run_id: ${{ inputs.release_run_id }}
      staging_run_id: ${{ inputs.staging_run_id }}
      release_workflow_name: Release Candidate
      staging_workflow_name: Deploy Staging
      release_branch: master
      release_artifact_pattern: ppclub-release-*
      staging_proof_artifact_prefix: staging-deploy-
      preflight_artifact_prefix: production-preflight-
      release_install_command: ./ops/ci-cd/deploy/release-install.sh
      runner_target_root: .artifacts/production-preflight-target
      require_remote_staging: ${{ inputs.require_remote_staging }}
      production_base_url: ${{ inputs.production_base_url }}
      confirm_production_health_check: ${{ inputs.confirm_production_health_check }}
      health_check_command: ./ops/ci-cd/deploy/health-check.sh
      artifact_retention_days: 14
      telegram_chat_id: ${{ vars.TELEGRAM_CHAT_ID }}
      telegram_notify_on: failure
    secrets:
      telegram_bot_token: ${{ secrets.TELEGRAM_BOT_TOKEN }}
```
