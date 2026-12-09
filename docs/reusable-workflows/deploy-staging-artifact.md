# `deploy-staging-artifact.yml`

> Status: active reusable workflow for runner-local staging proof
>
> Last updated: 2026-12-10 · [Workflow source](../../.github/workflows/deploy-staging-artifact.yml)

Reusable staging proof workflow for downloading an existing successful Release
Candidate artifact and installing it into an ephemeral GitHub runner target.

The install runs locally. Passing `staging_base_url` also runs the caller's
`staging_smoke_command` against that URL. The caller needs `actions: read` and
`contents: read` to retrieve the release and check out its scripts.

## Jobs

| Job | Purpose |
|---|---|
| `deploy-staging` | Resolve a successful release run, download and install its artifact, verify the manifest and audit, then write and upload staging proof. |
| `notify-telegram` | Report the final status according to `telegram_notify_on`. |

## Inputs

| Input | Required | Default |
|---|---:|---|
| `service_name` | yes | |
| `python_version` | yes | |
| `release_run_id` | no | Empty selects the latest successful release run. See [automatic selection and caller checks for explicit IDs](../service-contract.md#release-run-selection). |
| `release_workflow_name` | no | `Release Candidate` |
| `release_branch` | no | `master` |
| `release_artifact_pattern` | yes | |
| `release_install_command` | yes | |
| `runner_target_root` | no | `.artifacts/staging-target` |
| `staging_base_url` | no | empty |
| `tenant_hosts` | no | empty |
| `staging_smoke_command` | no | empty |
| `staging_proof_artifact_prefix` | no | `staging-deploy-` |
| `artifact_retention_days` | no | `14` |
| `telegram_chat_id` | no | empty, disables Telegram |
| `telegram_notify_on` | no | `failure` |

<a name="secrets"></a>

## Telegram Notifications

For the optional `telegram_bot_token` secret and delivery rules, see the
[shared notification contract](../service-contract.md#telegram-notifications).

## Output Artifacts

The artifact name is `<staging_proof_artifact_prefix><release_run_id>`.
With the default prefix it is `staging-deploy-<release_run_id>`.

The artifact contains:

- [`staging-proof.json` fields read by preflight](../service-contract.md#staging-proof-fields)
- `release-manifest.json`
- `deploy-audit.json`

## Wrapper Example

```yaml
jobs:
  deploy-staging-runner-local:
    if: ${{ inputs.deploy_target == 'runner-local' }}
    permissions:
      actions: read
      contents: read
    uses: wanth1997/cicd-workflow/.github/workflows/deploy-staging-artifact.yml@v0.13.0
    with:
      service_name: ppclub
      python_version: "3.11"
      release_run_id: ${{ inputs.release_run_id }}
      release_workflow_name: Release Candidate
      release_branch: master
      release_artifact_pattern: ppclub-release-*
      release_install_command: ./ops/ci-cd/deploy/release-install.sh
      runner_target_root: .artifacts/staging-target
      staging_base_url: ${{ inputs.staging_base_url }}
      tenant_hosts: ${{ inputs.tenant_hosts }}
      staging_smoke_command: ./ops/ci-cd/deploy/staging-smoke.sh
      staging_proof_artifact_prefix: staging-deploy-
      telegram_chat_id: ${{ vars.TELEGRAM_CHAT_ID }}
      telegram_notify_on: failure
    secrets:
      telegram_bot_token: ${{ secrets.TELEGRAM_BOT_TOKEN }}
```

Remote SSH staging remains service-owned until a real staging host is proven.
