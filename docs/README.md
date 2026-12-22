# Documentation index

Start with the public repository policy before contributing. To adopt a workflow, read the service contract and onboarding cookbook, then open the reference for your runtime.

## Guides and project records

| Document | Use |
|---|---|
| [Repository README](../README.md) | Choose a release tag, and configure or test the runner-pool actions and `release-store`. |
| [Public repository policy](public-repo-policy.md) | Check which files and values may be committed to this public repository. |
| [Service contract](service-contract.md) | Identify what the caller supplies, how shared inputs work, and when Telegram sends a message. |
| [Service onboarding cookbook](service-onboarding-cookbook.md) | Prepare service scripts and manifests, select caller wrappers, and verify each rollout stage. |
| [Project brief](project-brief.md) | Review the architecture, supported workflow families, and design decisions. |
| [Work log](work-log.md) | Trace changes by date and release. |
| [AGENTS.md](../AGENTS.md) | Find repository editing rules and local verification commands. |
| [CLAUDE.md](../CLAUDE.md) | Load the same contributor instructions through the Claude entry point. |
| [Documentation index](README.md) | Locate every Markdown document in the repository. |

## Reusable workflows

| Reference | Use |
|---|---|
| [PR CI · Python and Node](reusable-workflows/pr-ci-node-python.md) | Run backend tests, a PostgreSQL migration check, and frontend checks on a pull request. |
| [PR CI · Go and Node](reusable-workflows/pr-ci-go-node.md) | Run Go tests and frontend checks with configurable runner labels and backend locking. |
| [Release Candidate · Python and Node](reusable-workflows/release-candidate-node-python.md) | Build a release artifact with optional full test shards and caller-controlled migration and frontend checks. |
| [Release Candidate · Go and Node](reusable-workflows/release-candidate-go-node.md) | Build a release artifact after migration and frontend checks, alongside optional Go test shards. |
| [Deploy Dry Run](reusable-workflows/deploy-dry-run-artifact.md) | Build a release and rehearse its installation on the same runner. |
| [Deploy Staging](reusable-workflows/deploy-staging-artifact.md) | Install a successful release artifact on the runner and produce staging proof. |
| [Production Preflight](reusable-workflows/production-preflight-artifact.md) | Match a release artifact to staging proof and optionally run a confirmed read-only health check. |

The [Python PR CI wrapper](../examples/pr-ci-wrapper.yml) is a complete caller workflow. The [cookbook wrapper table](service-onboarding-cookbook.md#wrapper-範例索引) points to the other job examples and input tables.

## First local merge of this index

Earlier checkouts may have a private draft at `docs/README.md`. Before the
first merge that brings in this index, check the receiving checkout, whether
the histories can fast-forward or have diverged. If the path exists and is
untracked (including ignored files), move the draft to a private location
outside the checkout and verify its contents against the original, for example
with a checksum recorded before the move.

Set `reviewed_ref` to the reviewed branch or commit. Run this block from the
root of the receiving checkout. If it stops for a draft, preserve and verify
the draft first, then rerun the block.

```sh
(
  draft=docs/README.md
  if [ -e "$draft" ] || [ -L "$draft" ]; then
    tracked=$(git ls-files -- "$draft") || exit 1
    if [ "$tracked" != "$draft" ]; then
      printf '%s\n' "Stop before merging. Preserve the untracked $draft." >&2
      exit 1
    fi
  fi
  git merge --no-overwrite-ignore "${reviewed_ref:?Set reviewed_ref first}"
)
```
