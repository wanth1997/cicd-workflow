# cicd-workflow

Reusable GitHub Actions workflows and public-safe CI/CD documentation for
services owned by `wanth1997`.

This repository is public. It must contain only reusable workflow logic,
templates, examples, and documentation. Each consuming service keeps its
secrets and runtime configuration in its GitHub settings or on its target server.

## Current Scope

PR CI and Release Candidate support Python or Go backends with a Node
frontend. Deploy Dry Run builds and installs its own artifact on the runner.
Deploy Staging and Production Preflight consume an existing release artifact
and produce evidence for that release. See the [workflow references](docs/README.md#reusable-workflows).

The [pool actions](#pool-actions) select a runner and report job memory use.
[`release-store`](#release-store) hands files from one run to another through a
GitHub prerelease instead of an artifact.
This repository's [own CI](.github/workflows/ci.yml) parses workflow and action
YAML, tests the three actions, scans tracked files for public-safety issues,
and checks Markdown link paths on PRs to `main` and manual runs.

## Optional Telegram Notifications

All seven workflows support an optional status message. The
[service contract](docs/service-contract.md#telegram-notifications) documents
the caller settings, delivery conditions, and message contents.

## Pool Actions

A pool groups self-hosted runners by host and class. Jobs select a runner
with the label `pool-<host>-<class>`, where class is `heavy` or `light`.
The expected status publication interval is 30 seconds. An external publisher
writes each host's version 1 JSON document to a variable named
`POOL_STATUS_<HOST>` in a private status repository.

### `pool-pick`

It picks the pool host for a run's jobs. The jobs run there or wait there, or
the step fails; it never picks a GitHub-hosted runner. When the whole pool is
offline, runs wait or fail until it is back. Run it in a light job on the pool;
the other jobs read its outputs with `fromJSON`:

```yaml
jobs:
  pick:
    # A run that must not reach the pool asks for pool-refused, which no runner has.
    runs-on: >-
      ${{ (github.event_name == 'pull_request_target'
      || (startsWith(github.event_name, 'pull_request')
      && github.event.pull_request.head.repo.full_name != github.repository)
      || (github.event_name == 'workflow_run'
      && (github.event.repository.visibility != 'private'
      || github.event.workflow_run.head_repository.full_name != github.repository))
      || github.actor == 'dependabot[bot]' || github.triggering_actor == 'dependabot[bot]'
      || (github.event.repository.visibility != 'private' && github.event.repository.visibility != 'internal'))
      && 'pool-refused' || 'pool-ubuntu-light' }}
    outputs:
      runs_on_heavy: ${{ steps.pick.outputs.runs_on_heavy }}
      runs_on_light: ${{ steps.pick.outputs.runs_on_light }}
    steps:
      - id: pick
        uses: wanth1997/cicd-workflow/.github/actions/pool-pick@<full commit SHA>
        with:
          mode: ${{ vars.POOL_RUNNER }}
          token: ${{ secrets.POOL_PICK_TOKEN }}
          status-repo: example-org/pool-status
          runner-group-id: "42"
  build:
    needs: pick
    runs-on: ${{ fromJSON(needs.pick.outputs.runs_on_heavy) }}
    steps:
      - run: echo "Running on $RUNNER_NAME"
```

A failed step says why in an error annotation and the job summary, and writes
no output. Jobs that need the pick are then skipped, and GitHub counts a
skipped required check as passed. Make the required check a job with
`if: always()` that fails unless `needs.pick.result` and the results of the
jobs it covers are `success`.

Trust is decided twice. The `runs-on` of the pick job is the first layer: it
is evaluated before a runner is assigned, so an untrusted run asks for the
label `pool-refused` and reaches no runner. Never give a runner that label.
The job stays queued until GitHub fails it. Do not use `if:` for this, because
a skipped required check counts as passed. The action's own check, rule 1, is
the second layer: it runs when the pick job has already started, so it cannot
replace the first. Give every job that can start without a successful pick,
such as the `if: always()` check above, the same `runs-on` condition: without
it that job reaches the pool on an untrusted run too. List only the
repositories that need the pool in the runner group.

The action warns about every deprecated input that is set, then validates its
inputs. An unknown mode fails the step, and so does `github`, which was
removed. For valid inputs it applies these rules in order.

1. An untrusted run fails the step, whatever the mode, with no lookup: a
   `pull_request*` run whose head repository is not this repository (or is
   unknown), a `workflow_run` run whose triggering run's head repository is
   not this repository (or is unknown), a `workflow_run` run in a repository
   that is not private (`internal` is enough for the other events only), the
   event `pull_request_target`, an actor or triggering actor
   `dependabot[bot]`, a public repository, and a repository whose visibility
   is unknown.
2. An empty or invalid `runner-group-id` fails the step, with no lookup.
3. A status it cannot read fails the step, fixed modes too: an empty token, a
   failed request or a non-2xx answer, JSON it cannot read, a `v` other than
   1, a field it uses with the wrong type. Fields it does not know are
   ignored. `auto` and `pool` read hosts in order and stop at the first
   unreadable status. A fixed host mode reads only that host. A request of
   rule 3 or 4 refused for GitHub's rate limit is first waited for
   ([Rate limit](#rate-limit)); a status that still cannot be read fails the
   step and names the rate limit.
4. Production labels: a runner in this repository's runner list, or in the
   runner group `runner-group-id` of the repository's organization, with a
   `pool-*` label and a label containing `prod` (any case) fails the step.
   So does a runner list it cannot read in full (up to 5 pages of 100 per
   list), with one exception: when a runner list still cannot be read because
   the answer itself confirms a GitHub rate limit (HTTP 429, a numeric
   `retry-after`, or a message naming a rate limit; [Rate limit](#rate-limit))
   and at least one host that may be picked has a fresh, `accepting` status
   listing this repository with slots for every requested class, `pool-pick`
   picks by that status instead of failing and logs in one line that it
   picked by status and why. When the repository runner list hits that limit
   before the runner group list is read, `pool-pick` makes no request to the
   runner group list and says in the warning that the runner group list was
   not read (so a production runner or missing permission on the unread
   runner group list is not checked in that pick). Any other failure (bad
   token, missing permission — including a 403 permission error carrying
   `x-ratelimit-remaining: 0`, stale or missing status, no accepting host, or
   a production runner already seen on an earlier page) still fails the step.
   The action stops at the first problem.
5. Candidates have a status age of at most 120 seconds, measured from the
   variable's `updated_at` to the API response's `Date` (the pick runner's
   clock is the fallback). The state is `accepting`, `repos` contains the
   repository name without its owner (case-insensitive), and every requested
   class has at least one configured slot.
6. `auto` and `pool`: the candidate with the most free slots (`slots − busy − queued`)
   of the main class (`heavy` when `classes` has it, else `light`); a tie
   goes to `prefer`, then to the order of `hosts`. With `fill: prefer`,
   `prefer` takes the run whenever it is a candidate with a free slot of the
   main class (the reason ends in `(fill prefer)`); only when it is full, or
   not a candidate, does the run go to the candidate with the most free
   slots. When every candidate is full the run queues on the one with the
   fewest waiting jobs (a tie goes to `prefer`), whatever `fill` is and
   however many jobs wait. With no candidate the jobs wait (rule 7).
   With `slowdown` set, `fill` is not used: each candidate's finish is
   `ceil((busy + queued + heavy-jobs) / slots) × factor` on the main class,
   and the smallest finish takes the run (a tie goes to `prefer`, then to
   the order of `hosts`), whether or not that host has a free slot. The
   reason lists every candidate's finish, best first, for example
   `ubuntu finish 11.0 < win 14.0 (slowdown)`. A valid host id in `slowdown`
   that is not listed in `hosts` is ignored with a warning rather than
   failing the step.
   With `split-heavy: "true"` (`heavy` in `classes` and `heavy-jobs > 1`),
   each heavy job is assigned greedily to the candidate with the smallest
   single-job finish `ceil((busy + queued + assigned + 1) / slots) × factor`
   (a tie goes to `prefer`, then to `hosts`; without `slowdown` and with
   `fill: prefer`, `prefer`'s free slots fill first). `runs_on_heavy_jobs`
   and `heavy_runners` list the per-job assignments ordered fastest host
   first (`(factor, host != prefer, hosts order)`), so callers can place
   longer critical-path jobs at low indices and let shorter jobs overflow
   first. `runner` is the host with the most heavy jobs (tie to `prefer`,
   then `hosts`), and `runs_on_heavy` is `runs_on_heavy_jobs[0]`. With
   `split-heavy` empty or `"false"`, or `heavy-jobs` equal to `1`, all heavy
   jobs go to one host as before.
   In `auto` and `pool` heavy picks (`heavy` in `classes`) when `prefer` is
   a candidate (fresh, `accepting`, serves the repository, and has slots for
   every requested class), optional non-negative integers (`0` allowed,
   empty unlimited) bound overflow off `prefer` for both `split-heavy` and
   whole-run or single-job selection: `max-overflow-per-run` caps how many
   heavy jobs in one run may go to non-`prefer` hosts (`0` keeps all heavy
   jobs on `prefer`), and `max-overflow-ahead` caps how many queued heavy
   jobs may be waiting ahead on a non-`prefer` host before placement
   (`max(0, busy + queued + assigned − slots) ≤ N`; running jobs occupying
   slots do not count). Under `split-heavy`, remaining jobs stay on
   `prefer`; for an indivisible whole-run or single-job pick, non-`prefer`
   hosts that cannot take the run within both limits are excluded and the
   run stays on `prefer` if none qualify. Both caps are disabled when
   `prefer` is unavailable.
7. Waiting. A host can serve the run when it lists this repository and has a
   configured slot of every requested class; `classes.heavy.slots` of 0 still
   counts, because an `xl` job may borrow the heavy slots for a while.
   `auto` and `pool` with no candidate: the jobs wait on `prefer` whenever it
   can serve the run, also while its heavy slots are 0, otherwise on the first
   of `hosts` that can. A warning names each host's
   reason (offline and for how long, paused, held, draining, repo not in
   repos, no slot of a class). A host id as `mode` is fixed: the jobs wait on
   that host even when it is offline, paused, held or draining, and a warning
   says so. When no host (or not the fixed one) can serve the run, its jobs
   would never start, so the step fails. GitHub fails a job that has waited
   24 hours for a runner.
8. Fast lane. The status repository's variable `POOL_FAST_LANE` may mark one
   branch of one repository (`{"v": 1, "repo", "branch", "since", "until",
   "said"}`, `repo` a repository of the status repository's owner). The
   action reads it with the same token only when a host it could pick under
   rules 6 and 7 is fresh, accepting, serves the run, and has a valid `fast`
   field in its status. A run of the marked repository and branch (the head
   branch of a pull request, otherwise `github.ref_name`; read from the
   step's `GITHUB_HEAD_REF` and `GITHUB_REF_NAME`, never through an
   expression) goes to such a
   host even when its heavy slots are full (the pool runs it next), also
   when `classes.heavy.slots` is 0 because an `xl` job borrows them, ahead
   of `split-heavy`, `slowdown` and `fill`. Its `runs_on_heavy`
   and every entry of `runs_on_heavy_jobs` are that status's `fast.label`
   (`pool-<host>-heavy-fast`); `runs_on_light` follows rule 9. Anything else
   keeps the pick of rules 6 and 7: a
   host without `fast` (before the pool supports it, or after a rollback), a
   missing, malformed, not yet begun or ended mark, a read that fails.
   A mark is malformed when `until` is not after `since`, is more than 24
   hours after it, or a field does not match the copied schema. A `since`
   up to 5 minutes ahead of the API response's `Date` already counts.
   Unknown fields are ignored. The reason starts with `fast lane:`, and a
   `pool-pick fast lane:` line says why the mark was or was not used. The
   words of `said` are never printed.
9. Light host. When the run uses both classes and `mode` is not a host id,
   the light jobs stay on that host while it is fresh, accepting and has at
   least `light-jobs` (n, 1 when empty) free light slots. The other hosts
   that may take them are fresh, accept, list this repository and have
   light slots (they need no heavy slot). With fewer than n but more than 0
   free light slots on the heavy jobs' host, the light jobs go to such a
   host with more free light slots than the heavy jobs' host, the most free
   first (a tie goes to `prefer`, then to the order of `hosts`), and
   otherwise stay; the reason then ends with, for example,
   `; light on ubuntu: it has 2 free light slot(s), 1 on win for 2 light jobs`.
   With n = 1 this case never arises. With no free light slot on the heavy
   jobs' host they go to such a host with a free light slot, the most free
   first, with the same tie-break. When every light slot is taken
   they go to such a host with fewer waiting light jobs than the heavy jobs'
   host, the fewest first, and a tie keeps them with heavy. When heavy waits on a host that
   is stale or not accepting (rule 7), its light slots serve nobody: light
   goes to such a host whenever there is one, the most free first. `fill`
   and `slowdown` do not apply to light. When the light jobs
   move, the reason ends with `; light on <host>: ...`, for example
   `win has 1 free heavy slot(s) (fill prefer); light on ubuntu: it has 2 free light slot(s), win none`.
   When they stay, every output and line is what it was before this rule.
   A run with one class is picked by rules 6 and 7 alone.

The pick is only made when the pick job starts: "Re-run failed jobs" keeps
it, "Re-run all jobs" picks again.

| input | default | meaning |
|---|---|---|
| `mode` | `auto` when empty | `auto`, `pool` (the same as `auto`), or a host id from `hosts`; `github` was removed and fails the step |
| `token` | empty | read-only token (below); empty fails the step |
| `status-repo` | none, required | `owner/name` of the status repository |
| `hosts` | `win,ubuntu` | host ids to read, `POOL_STATUS_<HOST>` each; any lowercase id (`^[a-z][a-z0-9]*$`) except `auto`, `pool` and `github`, no fixed list |
| `classes` | `heavy,light` | classes the workflow uses |
| `github-heavy`, `github-light` | empty | Deprecated: ignored with a warning, whatever the value; the next minor version removes them |
| `prefer` | `ubuntu` if listed, otherwise the first of `hosts` | Wins ties and takes the first free slot with `fill: prefer`. Also the host the jobs wait on when none is accepting (rule 7). |
| `fill` | `spread` when empty | `spread`: most free slots first; `prefer`: `prefer` first while it has a free slot (rule 6); not used when `slowdown` is set; anything else fails the step |
| `slowdown` | empty | Empty: `fill` decides (rule 6). `<host>=<factor>[,<host>=<factor>]`: each host a distinct valid host id (not `auto`, `pool` or `github`), factor a decimal from 1.0 to 10.0 with at most two decimal places, a host not listed is 1.0; `auto` and `pool` pick the smallest finish (rule 6). A valid host id not in `hosts` is ignored with a warning. Usually `vars.POOL_SLOWDOWN`. Anything else fails the step. |
| `heavy-jobs` | `1` when empty | Main-class jobs this run expects, a positive integer (up to six digits); used by `slowdown` and `split-heavy`, and sets the length of `runs_on_heavy_jobs` and `heavy_runners`. Anything else fails the step. |
| `split-heavy` | empty (`false`) | `true` or `false` (empty is `false`): split `heavy-jobs` across accepting hosts by greedy expected finish (rule 6). Anything else fails the step. |
| `max-overflow-per-run` | empty | Empty: unlimited. Non-negative integer (up to six digits): in `auto` or `pool` heavy picks when `prefer` is available, caps how many heavy jobs in one run may overflow to non-`prefer` hosts (`0` keeps all heavy jobs on `prefer`; indivisible runs stay on `prefer` when `heavy-jobs` exceeds the limit; rule 6). Disabled when `prefer` is unavailable. Anything else fails the step. |
| `max-overflow-ahead` | empty | Empty: unlimited. Non-negative integer (up to six digits): in `auto` or `pool` heavy picks when `prefer` is available, caps how many queued heavy jobs may be waiting ahead on a non-`prefer` host before placement (`max(0, busy + queued + assigned − slots) ≤ N`; running jobs occupying slots do not count; rule 6). Disabled when `prefer` is unavailable. Anything else fails the step. |
| `light-jobs` | `1` | Light jobs this run has, a positive integer (up to six digits; empty is 1); used only by rule 9. Anything else fails the step. |
| `max-backlog` | empty | Deprecated: ignored with a warning, whatever the value; a full pool always queues. The next minor version removes it |
| `runner-group-id` | none, required | Organization runner group ID, 1–13 decimal digits with a nonzero first digit. A missing or invalid ID fails the step. |
| `pr-head-repo` | `github.event.pull_request.head.repo.full_name` | head repository of a pull request |
| `workflow-run-head-repo` | `github.event.workflow_run.head_repository.full_name` | head repository of the run that triggered a `workflow_run` run |
| `repository-visibility` | `github.event.repository.visibility` | `private` is trusted, `internal` too except for a `workflow_run` run; anything else fails the step |

| output | meaning |
|---|---|
| `runner` | `win`, `ubuntu`, ...: the heavy jobs' host when the run uses heavy (with `split-heavy` across multiple hosts, the host with the most heavy jobs, tie to `prefer`), else the light jobs' host |
| `runs_on_heavy`, `runs_on_light` | JSON for `runs-on`: `"pool-<host>-<class>"`, the fast lane's `"pool-<host>-heavy-fast"` for heavy (rule 8), or `runs_on_heavy_jobs[0]` with `split-heavy`; `runs_on_light` may name another host than `runner` (rule 9) |
| `reason` | one line: why |
| `runs_on_heavy_jobs` | JSON array of `runs-on` values, length `heavy-jobs`, ordered fastest host first (`(factor, host != prefer, hosts order)`) |
| `heavy_runners` | JSON array of host ids, length `heavy-jobs`, aligned with `runs_on_heavy_jobs` |
| `heavy_slowdown` | decimal string slowdown factor of `runner` (e.g. `"1.0"`, `"2.2"`); `"1.0"` when `slowdown` is unset |

#### Overflow with `slowdown`

A repository whose runs are slower on one host can let `pool-pick` weigh
that host's queue against the slowdown instead of pinning itself to the
faster host. For example, a run with nine heavy jobs that takes 2.2 times
as long on `ubuntu` as on `win`:

```yaml
jobs:
  pick:
    # A run that must not reach the pool asks for pool-refused, which no runner has.
    runs-on: >-
      ${{ (github.event_name == 'pull_request_target'
      || (startsWith(github.event_name, 'pull_request')
      && github.event.pull_request.head.repo.full_name != github.repository)
      || (github.event_name == 'workflow_run'
      && (github.event.repository.visibility != 'private'
      || github.event.workflow_run.head_repository.full_name != github.repository))
      || github.actor == 'dependabot[bot]' || github.triggering_actor == 'dependabot[bot]'
      || (github.event.repository.visibility != 'private' && github.event.repository.visibility != 'internal'))
      && 'pool-refused' || 'pool-ubuntu-light' }}
    outputs:
      runner: ${{ steps.pick.outputs.runner }}
      runs_on_heavy: ${{ steps.pick.outputs.runs_on_heavy }}
    steps:
      - id: pick
        uses: wanth1997/cicd-workflow/.github/actions/pool-pick@<full commit SHA>
        with:
          mode: ${{ vars.POOL_RUNNER }}
          token: ${{ secrets.POOL_PICK_TOKEN }}
          status-repo: example-org/pool-status
          runner-group-id: "42"
          prefer: win
          slowdown: ${{ vars.POOL_SLOWDOWN }}   # ubuntu=2.2
          heavy-jobs: "9"
  test:
    needs: pick
    runs-on: ${{ fromJSON(needs.pick.outputs.runs_on_heavy) }}
    timeout-minutes: ${{ needs.pick.outputs.runner == 'ubuntu' && 90 || 35 }}
    steps:
      - run: echo "Running on $RUNNER_NAME"
```

With 2 heavy slots on each host and `ubuntu` idle, `ubuntu`'s finish is
`ceil(9 / 2) × 2.2 = 11.0`. The run stays on `win` while `win`'s finish is
smaller: idle (5.0), 2 busy (6.0), 2 busy and 9 queued (10.0). With 2 busy
and 16 queued (14.0) it goes to `ubuntu`. The heavy jobs go to the one
host picked; give them a timeout that fits the slower host, as above, by
reading `runner` or `heavy_slowdown`. Light jobs can run on another host
(rule 9), so `runner` does not say where they run. `hosts` must still list
both hosts.

To let a multi-job run overflow individual heavy jobs instead of moving the
whole run at once, add `split-heavy: "true"` and index `runs_on_heavy_jobs`
and `heavy_runners` (putting longer jobs at low indices, which receive the
fastest host first). Optionally add `max-overflow-per-run` and
`max-overflow-ahead` to bound how many jobs overflow off `prefer` while
`prefer` is available (both caps automatically turn off if `prefer` goes
offline or stops accepting):

```yaml
jobs:
  pick:
    # A run that must not reach the pool asks for pool-refused, which no runner has.
    runs-on: >-
      ${{ (github.event_name == 'pull_request_target'
      || (startsWith(github.event_name, 'pull_request')
      && github.event.pull_request.head.repo.full_name != github.repository)
      || (github.event_name == 'workflow_run'
      && (github.event.repository.visibility != 'private'
      || github.event.workflow_run.head_repository.full_name != github.repository))
      || github.actor == 'dependabot[bot]' || github.triggering_actor == 'dependabot[bot]'
      || (github.event.repository.visibility != 'private' && github.event.repository.visibility != 'internal'))
      && 'pool-refused' || 'pool-ubuntu-light' }}
    outputs:
      runs_on_heavy_jobs: ${{ steps.pick.outputs.runs_on_heavy_jobs }}
      heavy_runners: ${{ steps.pick.outputs.heavy_runners }}
    steps:
      - id: pick
        uses: wanth1997/cicd-workflow/.github/actions/pool-pick@<full commit SHA>
        with:
          mode: ${{ vars.POOL_RUNNER }}
          token: ${{ secrets.POOL_PICK_TOKEN }}
          status-repo: example-org/pool-status
          runner-group-id: "42"
          prefer: win
          slowdown: ${{ vars.POOL_SLOWDOWN }}   # ubuntu=2.2
          heavy-jobs: "4"
          split-heavy: "true"
          max-overflow-per-run: "2"
          max-overflow-ahead: "2"
  heavy:
    needs: pick
    strategy:
      matrix:
        slot: [0, 1, 2, 3]
    runs-on: ${{ fromJSON(needs.pick.outputs.runs_on_heavy_jobs)[matrix.slot] }}
    timeout-minutes: ${{ fromJSON(needs.pick.outputs.heavy_runners)[matrix.slot] == 'ubuntu' && 90 || 35 }}
    steps:
      - run: echo "Running on $RUNNER_NAME"
```

The step writes the pick line `pool-pick: <mode> picks <runner>: <reason>`
whole into a notice (a warning when the jobs wait for a host that is not
ready, or when the pick falls back to host status after a runner-list rate
limit) and into the job summary; reports read it from the annotation. A
refusal is the error `pool-pick: <mode> fails: <reason>` in the same places.
An invalid input, the removed mode `github` included, is an error that names
the input, also in both places. One
`pool-pick detail:` log line per host shows its state, status age and slots.

The token needs read access to the status repository's Actions variables,
Administration read on the repository (its runner list), and the
organization's Self-hosted runners read (the runner group's runners). It
reaches `curl` only on stdin (`--header @-`); it is never in the arguments,
the log or the outputs, and the responses and their headers are not printed.

#### Rate limit

GitHub refuses a request over its rate limit with HTTP 403 or 429. The
action takes such an answer for a rate limit when `x-ratelimit-remaining` is
`0`, `retry-after` is a number of seconds, the status is 429, or the answer's
message names a rate limit. Any other 403, such as a missing permission,
fails the step at once.

- It waits until `x-ratelimit-reset` (when `x-ratelimit-remaining` is `0`) or
  for `retry-after`, the longer when both apply, and sends the same request
  again. A notice says how long and until when, before each wait.
- All waits of one pick add up to at most 300 seconds. The pick holds a light
  slot while it waits: 300 seconds sit out a secondary limit (GitHub's advice
  without a header is a minute) or the end of the hourly window, not a whole
  hour. A request waits at least 5 seconds, then 10, 20, 40 and so on each
  time it is refused again, so repeats are never a tight loop; that minimum is
  cut to what is left of the 300. Give the pick job a `timeout-minutes` of 10
  or more, or none.
- A limit that ends after the 300 seconds, or one with a missing or malformed
  header, is not waited for. When a runner list cannot be read and the answer
  itself confirms a rate limit (HTTP 429, a numeric `retry-after`, or a
  message naming a rate limit — not a 403 permission error with
  `x-ratelimit-remaining: 0` alone), any status read before an earlier wait is
  read again; if a host that may be picked is fresh, `accepting`, lists this
  repository, and has slots for every requested class, `pool-pick` picks by
  that status with a warning annotation and `reason` ending in
  `; picked by status: GitHub API rate limit exceeded (HTTP <status>) on <list>`
  (plus `; the runner group list was not read` when the repository runner list
  was limited before the runner group list was read). It never falls back to a
  GitHub-hosted runner, and outputs and choices are unchanged whenever both
  runner lists can be read.
- This fallback helps when a rate limit hits only the runner lists (for
  example a secondary limit on the runner list endpoints) or when the quota
  runs out between the status reads and the runner list reads. Because host
  statuses and runner lists use the same token, if the whole quota is already
  used up before the pick starts (or still used up when statuses are read
  again after a wait), the status read fails after any bounded wait and the
  step fails naming the quota.
- Otherwise — when a host status itself cannot be read, when a 403 refusal
  does not itself confirm a rate limit, or when no host that may be picked is
  fresh and `accepting` — the step fails and says when the limit ends; re-run
  all jobs after that:
  `GitHub API rate limit exceeded (HTTP 403), not a fault in the code: it ends at 2026-11-18 03:47:00 UTC, re-run all jobs after that (a pick waits at most 300s in all, 0s used)`.
  That time is always GitHub's. When its headers say that the limit is over
  and it still refuses, the message says it `cannot tell when it ends`. With
  a missing or malformed header it says GitHub did not say when it ends.
- What was read before a wait is read again after it, before the pick is
  made: each status, and each runner list from page 1, also when the wait was
  between two of its pages. Rules 4 and 5 never judge an old one. The fast
  lane's mark is not waited for: a limit there is a failed read (rule 8).

An ordinary pick makes 4 requests: one status per host (two by default), the
repository runner list and the runner group's. A fixed host makes 3. The fast
lane's mark is one more, and so is each further 100 runners in a list; a wait
adds the reads above. The rules need them all: each list holds runners the
other does not, and each status and the mark are read only when their rule
asks for them. The limit of a personal access token belongs to its user, who
shares it with all their other tokens and tools, so it can be used up without
a single pick.

### `pool-evidence`

Put it last in every pool job with `if: always()`:

```yaml
      - if: always()
        uses: wanth1997/cicd-workflow/.github/actions/pool-evidence@476af6b645a35bd8f636d81073943cbe23fb5fd1
```

It prints one line from the memory cgroup the step runs in (the job's
container on a pool runner), as a notice (a warning when `oom_kill` is above
0) and in the job summary, and never fails the job:

```text
pool-evidence: runner=pool-win-heavy-example-app-1234 pool=yes cgroup=v2 peak_mb=2600 limit_mb=4096 failcnt=12 oom_kill=0
```

| output | cgroup v2 | cgroup v1 |
|---|---|---|
| `peak_mb` | `memory.peak` | `memory.max_usage_in_bytes` |
| `limit_mb` | `memory.max` (`max` for none) | `memory.limit_in_bytes` |
| `failcnt` | `memory.events` `max` | `memory.failcnt` |
| `oom_kill` | `memory.events` `oom_kill` | `memory.oom_control` `oom_kill` |

A value it cannot read is `n/a`. Every value is `n/a` when the step's
membership in `/proc/self/cgroup` cannot be mapped under the cgroup mount.
The mount root is read in two cases only:

- the membership is exactly `/` (a cgroup namespace, as in a container on a
  cgroup v2 host);
- `/proc/self/mountinfo` shows the memory cgroup mount (`/sys/fs/cgroup/memory`
  on v1, `/sys/fs/cgroup` on v2) with a root field equal to the membership
  path, character for character. That is a container without a cgroup
  namespace whose mount is a bind mount of its own cgroup, as Docker makes on
  a cgroup v1 host: the membership is the host-side path
  (`/ci-pool.slice/docker-<id>.scope`) and the figures sit at the mount root.

Any other membership is looked up below the mount. A path with `..`, one that
is not visible, a mount root that differs, a mount of another type or
controller, a mount covered by a later one, or a `mountinfo` that is missing
or unreadable never falls back to the root's figures.

### Tests and fixtures

```bash
bash .github/actions/pool-pick/test.sh
bash .github/actions/pool-evidence/test.sh
```

`pool-pick`'s test serves fixture responses through a stand-in `curl`; it
makes no network request. `.github/actions/pool-pick/fixtures/status-*.json`
derive from the status format's own examples in the private pool
repository at commit `7a09a332f27924b3f1000329a8580c571d56f1b7` (`tests/fixtures/pool/status-*.json`), with
the repository names and the host name replaced by fake values
(`example-app`, `pool-canary`, `example-host`). The local fixtures also use
the `v0.13.0` host IDs `win` and `ubuntu`. The fast lane's files
`fast-lane-v1.schema.json` (`pool/config/`), `fast-lane-*.json`,
`status-valid-win-fast.json` and `status-invalid-fast-label.json`
(`tests/fixtures/pool/`) are copies from commit
`9f15443362113ee5b4414d46bc4a7777dc26ce39`, with the same replacement of
names. The schema's `$id` was also replaced. The test checks that
`pick.py` reads every mark fixture as the format's reader does, and that
its patterns match the schema copy. Copy the files again from the source
at each release that follows a format change, and record the new SHA here.

## Release Store

`release-store` hands files from one run to another, on any host, through a
GitHub Release in the caller's own repository: a release candidate for the
deploy, the proof of a deploy, a file for people to download. It takes the
place of `upload-artifact` and `download-artifact`. The release is always a
prerelease, so it never becomes the repository's latest release.

| tag | use |
|---|---|
| `rc-<sha>` | the build of one commit (the full 40-character SHA) |
| `ci-<workflow>-<run_id>` | the files of one run; `<workflow>` is letters and digits, joined by single `.`, `_` or `-` |

Any other tag fails the step, so the action cannot touch a version tag.

### Usage

Give only the job that needs it the write permission. `put` and `prune` need
`contents: write`; `get` needs `contents: read`.

```yaml
# The run that builds.
jobs:
  build:
    runs-on: ${{ fromJSON(needs.pick.outputs.runs_on_heavy) }}
    needs: pick
    permissions:
      contents: write
    # The same group as the prune of this prefix (see prune below).
    concurrency:
      group: release-store-rc
      queue: max
    steps:
      - uses: actions/checkout@v6
      - run: ./scripts/build-release.sh   # writes dist/app.tar.gz
      - id: put
        uses: wanth1997/cicd-workflow/.github/actions/release-store@<full commit SHA>
        with:
          action: put
          tag: rc-${{ github.sha }}
          files: |
            dist/app.tar.gz
            dist/manifest.json
      # Pass both on to the other run, here as inputs of its workflow.
      # Dispatching needs a token with actions: write.
      - env:
          GH_TOKEN: ${{ secrets.DISPATCH_TOKEN }}
          TAG: ${{ steps.put.outputs.tag }}
          SHA256: ${{ steps.put.outputs.sha256 }}
        run: |
          jq -n --arg ref "$GITHUB_REF_NAME" --arg tag "$TAG" --arg sha256 "$SHA256" \
            '{ref: $ref, inputs: {tag: $tag, sha256: $sha256}}' |
            curl --fail --silent --show-error --request POST --data @- \
              --header @<(printf 'Authorization: Bearer %s\n' "$GH_TOKEN") \
              "$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/actions/workflows/deploy.yml/dispatches"
```

```yaml
# deploy.yml, another run, maybe on another host.
on:
  workflow_dispatch:
    inputs:
      tag: { required: true, type: string }
      sha256: { required: true, type: string }
jobs:
  deploy:
    runs-on: [self-hosted, example-deploy]
    permissions:
      contents: read
    steps:
      - uses: wanth1997/cicd-workflow/.github/actions/release-store@<full commit SHA>
        with:
          action: get
          tag: ${{ inputs.tag }}
          sha256: ${{ inputs.sha256 }}
          dest: release
      - run: ls -l release
```

```yaml
# prune.yml: one job for each prefix, each with its own group and number of days.
on:
  schedule:
    - cron: "17 3 * * *"
jobs:
  prune:
    runs-on: pool-ubuntu-light
    permissions:
      contents: write
    concurrency:
      group: release-store-rc
      queue: max
    steps:
      - uses: wanth1997/cicd-workflow/.github/actions/release-store@<full commit SHA>
        with:
          action: prune
          prefix: rc-
          days: "30"
```

### `put`

It uploads into a draft and publishes the draft when every file is there and
GitHub reports the size and sha256 that were sent. When GitHub reports no
sha256, `put` downloads the file from the draft and compares that. `get` cannot
see a draft, so it never gets part of an upload. When a step fails, it deletes its draft; one
left by a killed runner is deleted by `prune`.

A tag that is already published is never changed:

- The same file names with the same sha256: the step succeeds with the same
  outputs. A job can be run again after it published.
- Anything else fails and names the files that differ. A build that gives other
  bytes each time cannot be put twice under one tag. Delete the old release
  first (`gh release delete <tag> --cleanup-tag`) or make the build
  reproducible.
- The proof of a deploy is a file of another run: put it under its own
  `ci-<workflow>-<run_id>` tag, not into the `rc-` release.

It also fails when the tag exists on another commit or belongs to a full
release.

A file must be under 2 GiB, not empty, and have a name GitHub keeps: letters,
digits, `.`, `_` and `-`, starting with a letter, digit or `_` and not ending
with `.`. This is checked before the first request.

In a public repository anyone can download the files, so `put` fails there
unless `allow-public` is `true`. Never put a secret into a release: everybody
who can read the repository can read it.

A new tag points to the commit in an `rc-` tag, or to `GITHUB_SHA`. GitHub
refuses that with 403 or 404 when the commit's files under
`.github/workflows/` differ from the default branch's, and
[`GITHUB_TOKEN` cannot be given the permission](https://docs.github.com/en/rest/releases/releases#create-a-release).
This also happens to an older commit once a workflow change is merged after it.
Set `target: ${{ github.event.repository.default_branch }}` where that can
happen. The tag then points to that branch's commit of the moment; the commit
that was built is in the release text and in the `rc-` tag's name. With
`target` set, the commit of an existing tag is not checked.

### `get`

It downloads to a temporary directory, compares every file with `sha256`, and
moves the files to `dest` only when all of them match. After a failure none of
them is in `dest`. A file that is already in `dest` fails the step, and so does
a tag that belongs to a full release.

`sha256` must come from the run that built the files, by a way that does not
pass through the release: a workflow input, or a job output in the same run.
Then a match proves that the files are the ones that run put, whoever has
written to the release since.

An empty `sha256` fails the step, so an expression that turned out empty does
not switch the check off. `unverified: "true"` downloads without it and warns:

- It proves that each file is complete and is what GitHub stores under that tag
  now, by the digest GitHub reports. When it reports none, the step fails.
- It does not prove who put the file there or that it is the one that was
  built. Anyone with `contents: write`, and every job with such a token, can
  delete the release and publish another under the same tag. Do not deploy such
  a file.

### `prune`

It deletes the prereleases with the given prefix that were published more than
`days` days ago by GitHub's clock, and their tags. It prints the whole list
before the first deletion; `dry-run: "true"` stops there.

- `prefix` is `rc-` or `ci-<workflow>-`. An empty or wider one (`v`, `ci-`)
  fails the step. What follows it must be exactly a commit SHA or a run ID, so
  `ci-soak-` does not touch `ci-soak-long-123`.
- A release that is not a prerelease is never deleted.
- A draft that `put` left behind counts from the time in its text. Its tag is
  not deleted. Other drafts are not touched.
- Each release is read again just before its deletion, by the same rules as the
  list. One that changed since is skipped with a warning.
- The list must be complete: more than 100 pages of 100 releases fail the step
  before anything is deleted, with `dry-run` too.
- After it deleted a release, it looks at the tag again. When the tag points
  elsewhere or another release uses it, it keeps the tag and warns. When it
  cannot find out, it keeps the tag and fails.

GitHub cannot delete a tag on a condition. A release published in the moment
between that last look and the deletion loses its tag. Therefore give every job
that puts under a prefix and the job that prunes it the same `concurrency`
group, as in the examples. The group must have
[`queue: max`](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax):
without it a job that waits is canceled when the next one arrives. The jobs of
a group run one at a time, so `put` jobs of one prefix wait for each other too.

### Inputs and outputs

| input | used by | default | meaning |
|---|---|---|---|
| `action` | all | none, required | `put`, `get` or `prune` |
| `token` | all | `github.token` | token for the caller's repository |
| `tag` | `put`, `get` | none, required | `rc-<sha>` or `ci-<workflow>-<run_id>` |
| `files` | `put`, `get` | empty | `put`: paths, one per line, no patterns. `get`: file names, one per line; empty is all in `sha256`, or all in the release with `unverified` |
| `target` | `put` | the commit | commit or branch a new tag points to |
| `allow-public` | `put` | `false` | `true`: upload although anyone can download |
| `sha256` | `get` | empty | JSON object of file name to sha256, as `put` outputs it |
| `unverified` | `get` | `false` | `true`: download without `sha256` |
| `dest` | `get` | `.` | directory for the files, created when missing |
| `prefix` | `prune` | none, required | `rc-` or `ci-<workflow>-` |
| `days` | `prune` | none, required | 1 to 9999 |
| `dry-run` | `prune` | `false` | `true`: list only |

| output | from | meaning |
|---|---|---|
| `tag` | `put`, `get` | the tag |
| `sha256` | `put`, `get` | one line of JSON: `{"app.tar.gz":"<sha256>"}` |
| `pruned` | `prune` | JSON array of the tags whose release was deleted; with `dry-run`, would be |

The runner needs `bash` (3.2 or newer), `curl` (7.58 or newer), `jq` (1.6 or
newer), `sha256sum` or `shasum`, and the usual `cat`, `cut`, `grep`, `mkdir`,
`mktemp`, `mv`, `rm`, `sed`, `tail`, `tr` and `wc`. It does not need `gh`. `get`
needs free space for the files in `RUNNER_TEMP`.

Inputs reach the script as environment variables, never as shell text. The
token reaches `curl` only on stdin; it is not in the arguments, the log or the
outputs. A failure is an error annotation and a job summary line with the
cause: the missing permission, the tag that exists, the sha256 that differs.

`bash .github/actions/release-store/test.sh` runs all of this against a
stand-in `curl`; it makes no network request.

## Non-Goals

Each service owns remote SSH staging and production deployment. The
[onboarding cookbook](docs/service-onboarding-cookbook.md#production-deploy-抽取準則)
records the criteria for sharing those workflows. The
[public repository policy](docs/public-repo-policy.md) lists data that must
stay in the consuming service.

## Read Order

The [documentation index](docs/README.md) links the policy, service contract,
onboarding cookbook, workflow references, and caller examples in reading order.

## Versioning

Pin reusable workflows to a release tag that includes the inputs your caller uses.

```yaml
uses: wanth1997/cicd-workflow/.github/workflows/pr-ci-node-python.yml@v0.14.0
```

Pin the actions ([pool actions](#pool-actions), [`release-store`](#release-store))
to the release's full 40-character commit SHA.

### v0.21.0

- `pool-pick` waits out a GitHub rate limit that ends within 300 seconds and
  then reads the runner lists and statuses again; a longer one fails the step
  and says when it ends ([Rate limit](#rate-limit)). Give the pick job a
  `timeout-minutes` of 10 or more, or none.

### v0.20.0

- `pool-pick` never picks a GitHub-hosted runner: the jobs run on the pool,
  wait there, or the step fails. Mode `github` is removed and fails the step;
  `github-heavy`, `github-light` and `max-backlog` are ignored with a warning.
  Before moving the pin, give the required check the `if: always()` job
  described under [`pool-pick`](#pool-pick), because GitHub counts a skipped
  required check as passed.
- New action [`release-store`](#release-store): `put`, `get` and `prune` files
  in a prerelease of the caller's own repository.
