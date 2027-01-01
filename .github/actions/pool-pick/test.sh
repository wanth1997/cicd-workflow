#!/usr/bin/env bash
# pool-pick (pick.py): every rule of runner-pool §7.2 and the scenarios of the
# pick-runner test it replaces, against a stand-in curl that serves fixture
# files. The status fixtures are copies of the format's own examples (see
# README.md for their source). No network: the stand-in curl is first on PATH.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fixtures="$here/fixtures"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "pool-pick test: $*" >&2; exit 1; }
cases=0

mkdir -p "$tmp/bin" "$tmp/runner"
cat > "$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
# Stand-in curl: records its arguments and stdin, serves $FAKE_DIR/<route>.body
# with the HTTP status in $FAKE_DIR/<route>.status (default 200, "fail" exits 7);
# page N > 1 of a list is the route <route>.pN. A missing body is a 404.
# Answers in $FAKE_QUEUE (<route>.NNN.status, .head, .body) go first, once each.
printf '%s\n' "$@" >> "$FAKE_DIR/args"
cat >> "$FAKE_DIR/stdin"
out="" head="" url=""
while (($#)); do
  case "$1" in
    --output) out="$2"; shift ;;
    --dump-header) head="$2"; shift ;;
    *) url="$1" ;;
  esac
  shift
done
printf '%s\n' "$url" >> "$FAKE_DIR/urls"
case "$url" in
  */actions/variables/POOL_FAST_LANE) route=mark ;;
  */actions/variables/POOL_STATUS_*) route="var-$(printf '%s' "${url##*POOL_STATUS_}" | tr '[:upper:]' '[:lower:]')" ;;
  */actions/runner-groups/*/runners\?*) route=group-runners ;;
  */actions/runners\?*) route=repo-runners ;;
  *) route=unknown ;;
esac
page=1
if [[ "$url" == *'&page='* ]]; then page="${url##*&page=}"; fi
if [[ "$page" != 1 ]]; then route="$route.p$page"; fi
for next in "${FAKE_QUEUE:-/nonexistent}/$route".[0-9]*.head; do
  [[ -f "$next" ]] || break
  next="${next%.head}"
  status="$(cat "$next.status")"
  { printf 'HTTP/2 %s\r\ndate: %s\r\n' "$status" "$FAKE_DATE"; cat "$next.head"; printf '\r\n'; } > "$head"
  cp "$next.body" "$out"
  mv "$next.head" "$next.served"
  printf '%s' "$status"
  exit 0
done
status=200
if [[ -f "$FAKE_DIR/$route.status" ]]; then status="$(cat "$FAKE_DIR/$route.status")"; fi
if [[ "$status" == fail ]]; then exit 7; fi
if [[ -f "$FAKE_DIR/$route.body" ]]; then cp "$FAKE_DIR/$route.body" "$out"; else
  printf '{"message":"Not Found"}' > "$out"; status=404; fi
if [[ -n "${FAKE_NO_DATE:-}" ]]; then printf 'HTTP/2 %s\r\n\r\n' "$status" > "$head"; else
  printf 'HTTP/2 %s\r\ndate: %s\r\n\r\n' "$status" "$FAKE_DATE" > "$head"; fi
printf '%s' "$status"
EOF
chmod +x "$tmp/bin/curl"
fake_date="Wed, 18 Nov 2026 03:00:00 GMT"

# var HOST FIXTURE AGE_SECONDS [PATH=JSON ...]: the variable response for
# POOL_STATUS_<HOST>, the fixture's value patched (classes.heavy.busy=2), its
# updated_at AGE_SECONDS before the stand-in's Date header.
var() {
  local host="$1" fixture="$2" age="$3"
  shift 3
  python3 -I - "$fixtures/$fixture" "$age" "$tmp/var-$host.body" "$fake_date" "$@" <<'PY'
import datetime, email.utils, json, sys
src, age, dst, date, patches = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5:]
text = open(src, encoding="utf-8").read().strip()
if patches:
    doc = json.loads(text)
    for patch in patches:
        path, _, value = patch.partition("=")
        node, keys = doc, path.split(".")
        for key in keys[:-1]:
            node = node[key]
        if value == "DELETE":
            del node[keys[-1]]
        else:
            node[keys[-1]] = json.loads(value)
    text = json.dumps(doc)
now = email.utils.parsedate_to_datetime(date)
updated = (now - datetime.timedelta(seconds=age)).strftime("%Y-%m-%dT%H:%M:%SZ")
json.dump({"name": "POOL_STATUS_X", "value": text, "created_at": "2026-11-01T00:00:00Z",
           "updated_at": updated}, open(dst, "w", encoding="utf-8"))
PY
  rm -f "$tmp/var-$host.status"
}
# runners ROUTE TOTAL ["label label" ...]: a runner list (repo-runners or
# group-runners) with one runner per argument.
runners() {
  local route="$1" total="$2"
  shift 2
  python3 -I - "$tmp/$route.body" "$total" "$@" <<'PY'
import json, sys
dst, total, runners = sys.argv[1], int(sys.argv[2]), sys.argv[3:]
json.dump({"total_count": total, "runners": [
    {"id": i, "name": f"runner-{i}", "status": "online",
     "labels": [{"id": j, "name": l, "type": "custom"} for j, l in enumerate(r.split())]}
    for i, r in enumerate(runners)]}, open(dst, "w", encoding="utf-8"))
PY
  rm -f "$tmp/$route.status"
}
http() { printf '%s' "$2" > "$tmp/$1.status"; } # ROUTE CODE|fail

# The default world: win accepting with no free heavy slot, ubuntu accepting with
# two free heavy slots, both list example-app, both fresh; no production runner.
reset() {
  var win status-valid-win-accepting.json 10
  var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["pool-canary","example-app"]'
  runners repo-runners 2 "self-hosted Linux X64 pool-win-heavy" "self-hosted Linux X64 pool-ubuntu-light"
  runners group-runners 1 "self-hosted pool-ubuntu-heavy"
  rm -f "$tmp/unknown.body"
}

# pick [--no-group] [VAR=VALUE ...]: runs pick.py with runner-group-id 42
# (--no-group: without the variable); sets out, code, got, heavy, light,
# reason, calls. entry is what python3 runs.
entry=("$here/pick.py")
pick() {
  local group=(POOL_RUNNER_GROUP_ID=42)
  if [[ "${1:-}" == --no-group ]]; then group=(); shift; fi
  code=0
  : > "$tmp/out"
  : > "$tmp/summary"
  rm -f "$tmp/args" "$tmp/stdin" "$tmp/urls"
  out="$(cd "$tmp" && env -i PATH="$tmp/bin:$PATH" HOME="$HOME" FAKE_DIR="$tmp" FAKE_DATE="$fake_date" \
    RUNNER_TEMP="$tmp/runner" GITHUB_REPOSITORY=example-org/example-app GITHUB_EVENT_NAME=push \
    GITHUB_ACTOR=someone GITHUB_TRIGGERING_ACTOR=someone GITHUB_OUTPUT="$tmp/out" \
    GITHUB_STEP_SUMMARY="$tmp/summary" POOL_PICK_TOKEN=sekrit-token-value \
    POOL_STATUS_REPO=example-org/pool-status POOL_REPO_VISIBILITY=private ${group[@]+"${group[@]}"} "$@" \
    python3 -I "${entry[@]}" 2>&1)" || code=$?
  got="$(sed -n 's/^runner=//p' "$tmp/out")"
  heavy="$(sed -n 's/^runs_on_heavy=//p' "$tmp/out")"
  light="$(sed -n 's/^runs_on_light=//p' "$tmp/out")"
  reason="$(sed -n 's/^reason=//p' "$tmp/out")"
  heavy_jobs_out="$(sed -n 's/^runs_on_heavy_jobs=//p' "$tmp/out")"
  heavy_runners="$(sed -n 's/^heavy_runners=//p' "$tmp/out")"
  heavy_slowdown="$(sed -n 's/^heavy_slowdown=//p' "$tmp/out")"
  # No input, status or failure may ever name a GitHub-hosted runner.
  ! grep -q 'ubuntu-latest' <<<"$out" || fail "ubuntu-latest was printed ($*)"$'\n'"$out"
  ! grep -q 'ubuntu-latest' "$tmp/out" "$tmp/summary" || fail "ubuntu-latest in the outputs or the summary ($*)"
  calls=0
  if [[ -f "$tmp/urls" ]]; then calls="$(wc -l < "$tmp/urls" | tr -d ' ')"; fi
}
# want CASE RUNNER: the step passed and picked RUNNER.
want() {
  cases=$((cases + 1))
  [[ "$code" == 0 && "$got" == "$2" ]] || fail "$1: want $2, got '${got}' (exit $code)"$'\n'"$out"
  [[ -z "$(ls -A "$tmp/runner")" ]] || fail "$1: pick.py left files in RUNNER_TEMP"
}
# refused CASE [TEXT]: the step failed, wrote no output at all, and one error
# annotation and the summary say so; the line contains TEXT.
refused() {
  cases=$((cases + 1))
  [[ "$code" == 1 && ! -s "$tmp/out" ]] || fail "$1: want a failed step without outputs, got '${got}' (exit $code)"$'\n'"$out"
  [[ "$(grep -c '^::error' <<<"$out")" == 1 ]] || fail "$1: not exactly one error"$'\n'"$out"
  says "$1" error " fails: "
  grep -qE '^    pool-pick: [a-z0-9]+ fails: ' "$tmp/summary" || fail "$1: not in the summary: $(cat "$tmp/summary")"
  [[ -z "${2:-}" ]] || says "$1" error "$2"
  [[ -z "$(ls -A "$tmp/runner")" ]] || fail "$1: pick.py left files in RUNNER_TEMP"
}
# says CASE KIND TEXT: a KIND (notice|warning|error) annotation holds the whole
# pick line and the line contains TEXT.
says() {
  local note
  note="$(grep "^::$2 title=pool-pick::pool-pick: " <<<"$out" || true)"
  [[ -n "$note" ]] || fail "$1: no $2 annotation with the pick line"$'\n'"$out"
  grep -qF -- "$3" <<<"$note" || fail "$1: the $2 does not say '$3'"$'\n'"$out"
}
# no_lookup CASE: nothing was asked of GitHub.
no_lookup() { [[ "$calls" == 0 ]] || fail "$1: $calls request(s) made"$'\n'"$(cat "$tmp/urls")"; }

### Outputs, the pick line and the token (pick-runner: "one runner of each kind online").
reset
pick
want "auto, ubuntu has room" ubuntu
[[ "$heavy" == '"pool-ubuntu-heavy"' && "$light" == '"pool-ubuntu-light"' ]] || fail "runs_on for ubuntu: $(cat "$tmp/out")"
[[ "$reason" == "ubuntu has 2 free heavy slot(s)" ]] || fail "reason output: '$reason'"
says "auto, ubuntu has room" notice "pool-pick: auto picks ubuntu: ubuntu has 2 free heavy slot(s)"
grep -qxF "    pool-pick: auto picks ubuntu: ubuntu has 2 free heavy slot(s)" "$tmp/summary" || fail "job summary: $(cat "$tmp/summary")"
# S6's pool_report.py reads the line from the annotation with this pattern.
python3 -I - "$(grep '^::notice title=pool-pick::' <<<"$out" | sed 's/^::notice title=pool-pick:://')" <<'PY' || fail "the annotation does not match pool_report's PICK_RE"
import re, sys
m = re.search(r"pool-pick: (?P<mode>[A-Za-z0-9_-]+) picks (?P<runner>[a-z0-9]+): (?P<reason>.*)", sys.argv[1])
assert m and m["mode"] == "auto" and m["runner"] == "ubuntu", sys.argv[1]
PY
grep -q sekrit "$tmp/args" && fail "the token reached curl's arguments"
grep -qx 'Authorization: Bearer sekrit-token-value' "$tmp/stdin" || fail "the token did not reach curl's stdin"
grep -q sekrit <<<"$out" && fail "the token was printed"
grep -q sekrit "$tmp/out" "$tmp/summary" && fail "the token reached the outputs or the summary"
[[ "$(sort -u "$tmp/stdin" | wc -l | tr -d ' ')" == 1 ]] || fail "curl's stdin holds more than the header"
grep -A1 -xF -- '--header' "$tmp/args" | grep -qxF -- '@-' || fail "curl does not read a header from stdin (--header @-)"
diff <(cat "$tmp/urls") <(printf '%s\n' \
  https://api.github.com/repos/example-org/pool-status/actions/variables/POOL_STATUS_WIN \
  https://api.github.com/repos/example-org/pool-status/actions/variables/POOL_STATUS_UBUNTU \
  'https://api.github.com/repos/example-org/example-app/actions/runners?per_page=100&page=1' \
  'https://api.github.com/orgs/example-org/actions/runner-groups/42/runners?per_page=100&page=1') ||
  fail "wrong requests"
pick GITHUB_API_URL=https://ghe.example.invalid/api/v3
want "GITHUB_API_URL is used" ubuntu
grep -q '^https://ghe.example.invalid/api/v3/repos/' "$tmp/urls" || fail "GITHUB_API_URL ignored: $(cat "$tmp/urls")"
pick POOL_MODE=auto
want "auto set explicitly" ubuntu
says "auto set explicitly" notice "pool-pick: auto picks ubuntu:"

### Rule 1: an untrusted run fails the step, whatever the mode, with no lookup.
pick GITHUB_EVENT_NAME=pull_request_target POOL_MODE=ubuntu
refused "event pull_request_target, pinned ubuntu" "pool-pick: ubuntu fails: untrusted run: event pull_request_target"
no_lookup "event pull_request_target"
# workflow_run: trusted when the repository is private and the triggering run's
# head repo is this repository; internal is enough for the other events only.
pick GITHUB_EVENT_NAME=workflow_run POOL_WORKFLOW_RUN_HEAD_REPO=example-org/example-app
want "workflow_run after a run of this repository" ubuntu
pick GITHUB_EVENT_NAME=workflow_run POOL_WORKFLOW_RUN_HEAD_REPO=Example-Org/Example-App
want "workflow_run after a run of this repository, other case" ubuntu
for mode in auto pool ubuntu; do
  pick GITHUB_EVENT_NAME=workflow_run POOL_WORKFLOW_RUN_HEAD_REPO=someone/example-app POOL_MODE=$mode
  refused "workflow_run after a fork's run, mode $mode" \
    "untrusted run: event workflow_run, the triggering run's head repo (someone/example-app) is another repository"
  no_lookup "workflow_run after a fork's run, mode $mode"
done
pick GITHUB_EVENT_NAME=workflow_run POOL_PR_HEAD_REPO=example-org/example-app
refused "workflow_run without its head repository" "the triggering run's head repo (unknown) is another repository"
no_lookup "workflow_run without its head repository"
for visibility in public ''; do
  pick GITHUB_EVENT_NAME=workflow_run POOL_WORKFLOW_RUN_HEAD_REPO=example-org/example-app POOL_REPO_VISIBILITY=$visibility
  refused "workflow_run of this repository, visibility '$visibility'" "untrusted run: the repository"
  no_lookup "workflow_run of this repository, visibility '$visibility'"
done
for mode in auto pool ubuntu; do
  pick GITHUB_EVENT_NAME=workflow_run POOL_WORKFLOW_RUN_HEAD_REPO=example-org/example-app POOL_REPO_VISIBILITY=internal POOL_MODE=$mode
  refused "workflow_run of this internal repository, mode $mode" "untrusted run: event workflow_run in a repository that is internal, not private"
  no_lookup "workflow_run of this internal repository, mode $mode"
done
for event in push schedule workflow_dispatch; do
  pick GITHUB_EVENT_NAME=$event POOL_REPO_VISIBILITY=internal
  want "$event in an internal repository" ubuntu
done
pick GITHUB_EVENT_NAME=pull_request POOL_PR_HEAD_REPO=example-org/example-app POOL_REPO_VISIBILITY=internal
want "a pull request from this internal repository" ubuntu
pick GITHUB_EVENT_NAME=workflow_run POOL_WORKFLOW_RUN_HEAD_REPO=example-org/example-app GITHUB_ACTOR='dependabot[bot]'
refused "workflow_run by Dependabot" "untrusted run: a Dependabot run"
pick GITHUB_EVENT_NAME=pull_request POOL_PR_HEAD_REPO=someone/example-app POOL_WORKFLOW_RUN_HEAD_REPO=example-org/example-app
refused "workflow-run-head-repo does not count for a pull request" "untrusted run: the pull request head repo"
pick GITHUB_EVENT_NAME=pull_request POOL_PR_HEAD_REPO=someone/example-app
refused "a pull request from a fork" "untrusted run: the pull request head repo (someone/example-app) is another repository"
no_lookup "a pull request from a fork"
# action.yml hands the triggering run's head repo to pick.py.
# shellcheck disable=SC2016 # the expressions are text here
for text in 'default: ${{ github.event.workflow_run.head_repository.full_name }}' \
  'POOL_WORKFLOW_RUN_HEAD_REPO: ${{ inputs.workflow-run-head-repo }}'; do
  grep -qF -- "$text" "$here/action.yml" || fail "action.yml has no '$text'"
done
pick GITHUB_EVENT_NAME=pull_request POOL_PR_HEAD_REPO=someone/example-app POOL_MODE=win
refused "a pull request from a fork, pinned win"
pick GITHUB_EVENT_NAME=pull_request_review POOL_PR_HEAD_REPO=someone/example-app
refused "a pull_request_review from a fork"
pick GITHUB_EVENT_NAME=pull_request
refused "a pull request without its head repository"
says "a pull request without its head repository" error "head repo (unknown)"
pick GITHUB_EVENT_NAME=pull_request POOL_PR_HEAD_REPO=example-org/example-app
want "a pull request from this repository" ubuntu
pick GITHUB_EVENT_NAME=pull_request POOL_PR_HEAD_REPO=Example-Org/Example-App
want "a pull request from this repository, other case" ubuntu
pick GITHUB_ACTOR='dependabot[bot]'
refused "a Dependabot run"
says "a Dependabot run" error "untrusted run: a Dependabot run"
no_lookup "a Dependabot run"
pick GITHUB_TRIGGERING_ACTOR='dependabot[bot]' POOL_MODE=pool
refused "a re-run triggered by Dependabot, mode pool"
pick POOL_REPO_VISIBILITY=public POOL_MODE=ubuntu
refused "a public repository, pinned ubuntu"
says "a public repository" error "untrusted run: the repository is public"
no_lookup "a public repository"
pick POOL_REPO_VISIBILITY=
refused "visibility unknown"
says "visibility unknown" error "visibility is unknown (treated as public)"
pick POOL_REPO_VISIBILITY=internal
want "an internal repository" ubuntu
pick GITHUB_ACTOR=someone GITHUB_EVENT_NAME=push
want "a push by a person" ubuntu

### Rule 2: mode github was removed; unknown modes fail.
removed() {
  cases=$((cases + 1))
  [[ "$code" == 1 && ! -s "$tmp/out" ]] || fail "$1: mode github was accepted: exit $code, runner '$got'"
  grep -q '^::error title=pool-pick::mode github was removed: pool-pick never picks a GitHub-hosted runner' <<<"$out" ||
    fail "$1: no error that says github was removed"$'\n'"$out"
  grep -q '^    pool-pick: mode github was removed: ' "$tmp/summary" || fail "$1: not in the summary: $(cat "$tmp/summary")"
  no_lookup "$1"
}
pick POOL_MODE=github
removed "mode github"
pick POOL_MODE=github POOL_STATUS_REPO=
removed "mode github without status-repo"
pick --no-group POOL_MODE=github
removed "mode github without runner-group-id"
pick POOL_MODE=github GITHUB_ACTOR='dependabot[bot]'
removed "mode github, untrusted"
# deprecated CASE NAME ...: one warning for each input NAME, and no other.
deprecated() {
  local case="$1" name
  shift
  [[ "$(grep -c '^::warning' <<<"$out" || true)" == "$#" ]] || fail "$case: not $# warning(s)"$'\n'"$out"
  for name in "$@"; do
    [[ "$(grep -c "^::warning title=pool-pick::$name is ignored and will be removed: " <<<"$out")" == 1 ]] ||
      fail "$case: not one warning for $name"$'\n'"$out"
  done
  ! grep -q 'OLD-VALUE' <<<"$out" || fail "$case: a value was printed"$'\n'"$out"
  ! grep -q 'OLD-VALUE' "$tmp/out" "$tmp/summary" || fail "$case: a value reached the outputs or the summary"
}
# A caller with several old settings sees all of them in one run, also when the
# step then fails on the mode or on another input.
old=(POOL_GITHUB_HEAVY=OLD-VALUE-1 POOL_GITHUB_LIGHT=OLD-VALUE-2 POOL_MAX_BACKLOG=OLD-VALUE-3)
pick POOL_MODE=github "${old[1]}"
removed "mode github with github-light"
deprecated "mode github with github-light" github-light
pick POOL_MODE=github "${old[@]}"
removed "mode github with every deprecated input"
deprecated "mode github with every deprecated input" github-heavy github-light max-backlog
for bad in POOL_MODE=nowhere POOL_HOSTS=WIN POOL_FILL=most POOL_SLOWDOWN=x POOL_LIGHT_JOBS=0; do
  pick "$bad" "${old[@]}"
  cases=$((cases + 1))
  [[ "$code" == 1 && ! -s "$tmp/out" ]] || fail "$bad with deprecated inputs: exit $code"
  deprecated "$bad" github-heavy github-light max-backlog
  error="$(sed -n 's/^::error title=pool-pick:://p' <<<"$out")"
  grep -qxF "    pool-pick: $error" "$tmp/summary" || fail "$bad: the error is not in the summary: $(cat "$tmp/summary")"
done
pick GITHUB_ACTOR='dependabot[bot]' "${old[@]}"
refused "untrusted with deprecated inputs"
deprecated "untrusted with deprecated inputs" github-heavy github-light max-backlog
# The inputs of the removed pick are ignored, whatever they hold: the outputs of
# a run without them, and one warning per input that names it, not its value.
for mode in auto pool ubuntu; do
  pick POOL_MODE=$mode
  want "without the ignored inputs, mode $mode" ubuntu
  grep -q '^::warning' <<<"$out" && fail "a warning without the ignored inputs, mode $mode"$'\n'"$out"
  cp "$tmp/out" "$tmp/out.plain"
  for old in github-heavy=POOL_GITHUB_HEAVY=ubuntu-latest github-light=POOL_GITHUB_LIGHT=ubuntu-latest \
    'github-heavy=POOL_GITHUB_HEAVY=[not json' 'github-light=POOL_GITHUB_LIGHT=["ubuntu-latest", "x"]' \
    max-backlog=POOL_MAX_BACKLOG=0 max-backlog=POOL_MAX_BACKLOG=two; do
    pick POOL_MODE=$mode "${old#*=}"
    want "ignored ${old#*=}, mode $mode" ubuntu
    cmp -s "$tmp/out" "$tmp/out.plain" || fail "${old#*=} changed the outputs, mode $mode"
    [[ "$(grep -c '^::warning' <<<"$out")" == 1 ]] || fail "${old#*=}: not one warning"$'\n'"$out"
    grep -q "^::warning title=pool-pick::${old%%=*} is ignored and will be removed: " <<<"$out" ||
      fail "${old#*=}: the warning does not name the input"$'\n'"$out"
  done
done
pick POOL_GITHUB_HEAVY=ubuntu-latest POOL_GITHUB_LIGHT=ubuntu-latest POOL_MAX_BACKLOG=0
want "all ignored inputs at once" ubuntu
[[ "$(grep -c '^::warning title=pool-pick::.* is ignored and will be removed: ' <<<"$out")" == 3 ]] ||
  fail "all ignored inputs: not three warnings"$'\n'"$out"
# pc and srv are the hosts' old ids: not in the default hosts, so not a mode.
for bad in macos-latest ubuntu-latest wsl mac ubuntu2 PC WIN pc srv; do
  pick POOL_MODE="$bad"
  cases=$((cases + 1))
  [[ "$code" == 1 && -z "$got" ]] || fail "mode $bad was accepted: exit $code, runner '$got'"
  grep -q '^::error title=pool-pick::mode must be' <<<"$out" || fail "mode $bad: no error"$'\n'"$out"
  no_lookup "mode $bad"
done
# Other inputs are checked before anything is read.
for bad in POOL_HOSTS=win,win POOL_CLASSES=heavy,gpu POOL_PREFER=ubuntu2 POOL_PREFER=pc POOL_STATUS_REPO=pool-status; do
  pick "$bad"
  cases=$((cases + 1))
  [[ "$code" == 1 && -z "$got" ]] || fail "$bad was accepted: exit $code, runner '$got'"
  grep -q '^::error title=pool-pick::' <<<"$out" || fail "$bad: no error"$'\n'"$out"
  no_lookup "$bad"
done
# A host id is checked by format only (lowercase letters and digits, starting
# with a letter); hosts lists the ids, so none is built in.
for bad in PC win,PC Win,ubuntu UBUNTU 2win win,pool-x win_2 'win ubuntu' win.2; do
  pick POOL_HOSTS="$bad"
  cases=$((cases + 1))
  [[ "$code" == 1 && -z "$got" ]] || fail "hosts $bad was accepted: exit $code, runner '$got'"
  grep -qF '::error title=pool-pick::hosts must be a comma-separated list of distinct host ids, each lowercase letters and digits starting with a letter (win, ubuntu, ubuntu2, ...)' <<<"$out" ||
    fail "hosts $bad: no hosts error"$'\n'"$out"
  no_lookup "hosts $bad"
done
# auto and pool are modes, github was one: never a host id.
for bad in win,github github auto pool pool,ubuntu ubuntu,auto; do
  pick POOL_HOSTS="$bad"
  cases=$((cases + 1))
  [[ "$code" == 1 && -z "$got" ]] || fail "hosts $bad (a reserved id) was accepted: exit $code, runner '$got'"
  grep -qF '::error title=pool-pick::hosts must not use auto, pool or github as a host id (they are reserved)' <<<"$out" ||
    fail "hosts $bad: no reserved-id error"$'\n'"$out"
  no_lookup "hosts $bad"
done
# An id with no status variable (a typo, a host not published yet) is unreadable.
pick POOL_HOSTS=win,wim
refused "hosts with an id that has no status"
says "hosts with an id that has no status" error "status unreadable: wim request failed (HTTP 404)"
grep -qxF https://api.github.com/repos/example-org/pool-status/actions/variables/POOL_STATUS_WIM "$tmp/urls" ||
  fail "wim: wrong requests: $(cat "$tmp/urls")"
pick POOL_HOSTS=win,ubuntu,ubuntu2 POOL_MODE=ubuntu2
refused "a third host, pinned, not published yet"
says "a third host" error "status unreadable: ubuntu2 request failed (HTTP 404)"

### Rule 3: a status that cannot be read fails the step, fixed modes too.
pick POOL_PICK_TOKEN=
refused "no token"
says "no token" error "status unreadable: the token is empty"
no_lookup "no token"
pick POOL_PICK_TOKEN= POOL_MODE=ubuntu
refused "no token, pinned ubuntu"
pick POOL_PICK_TOKEN=$'two\nlines'
refused "a token with a line break"
no_lookup "a token with a line break"
http var-ubuntu 401
pick
refused "HTTP 401"
says "HTTP 401" error "status unreadable: ubuntu request failed (HTTP 401)"
pick POOL_MODE=ubuntu
refused "HTTP 401, pinned ubuntu"
pick POOL_MODE=win
want "HTTP 401 on ubuntu, pinned win reads only win" win
reset
http var-win fail
pick
refused "curl fails"
says "curl fails" error "status unreadable: win request failed (curl exit 7)"
pick POOL_MODE=pool
refused "curl fails, mode pool"
reset
rm "$tmp/var-ubuntu.body"
pick
refused "ubuntu has no status variable"
says "ubuntu has no status variable" error "ubuntu request failed (HTTP 404)"
pick POOL_HOSTS=win
want "hosts win only" win
reset
printf 'not json' > "$tmp/var-win.body"
pick
refused "a response that is not JSON"
says "a response that is not JSON" error "status unreadable: win response is not json"
printf '{"name":"POOL_STATUS_WIN","updated_at":"2026-11-18T02:59:50Z"}' > "$tmp/var-win.body"
pick
refused "a variable without a value"
var win status-valid-win-accepting.json 10
python3 -I -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["updated_at"]="yesterday"; json.dump(d,open(p,"w"))' "$tmp/var-win.body"
pick
refused "a variable without a readable updated_at"
says "updated_at" error "win variable has no updated_at"
# The format's own examples: every invalid one is unreadable, except an unknown
# field (readers ignore fields they do not know, pool/docs/status.md).
for fixture in status-invalid-not-json status-invalid-unknown-version status-invalid-bool-seq \
  status-invalid-state status-invalid-missing-classes; do
  reset
  var win "$fixture.json" 10
  pick
  refused "$fixture"
  says "$fixture" error "status unreadable: win "
  pick POOL_MODE=win
  refused "$fixture, pinned win"
done
reset
var win status-invalid-unknown-version.json 10
pick
says "unknown version" error "win status has unknown version 2"
reset
var win status-invalid-extra-field.json 10
pick POOL_MODE=win
want "an unknown field is ignored" win
for fixture in status-valid-win-accepting status-valid-win-held status-valid-win-paused; do
  reset
  var win "$fixture.json" 10
  pick POOL_MODE=win
  want "$fixture is readable" win
done
for fixture in status-valid-ubuntu-accepting status-valid-ubuntu-draining; do
  reset
  var ubuntu "$fixture.json" 10 'repos=["example-app"]'
  pick POOL_MODE=ubuntu
  want "$fixture is readable" ubuntu
done
reset
var win status-valid-win-accepting.json 10 'v=true'
pick
refused "v true is not 1"
var win status-valid-win-accepting.json 10 'host="ubuntu"'
pick
refused "a status naming another host"
says "a status naming another host" error "win status names another host"
var win status-valid-win-accepting.json 10 'classes.light.busy=-1'
pick
refused "a negative count"
var win status-valid-win-accepting.json 10 'classes.heavy=DELETE'
pick
refused "no heavy class"
var win status-valid-win-accepting.json 10 'repos="example-app"'
pick
refused "repos not a list"
var win status-valid-win-accepting.json 10 'guard=DELETE' 'image=DELETE' 'refused_24h=DELETE'
pick POOL_MODE=win
want "fields pick does not use may be missing" win

### Rule 4: a pool runner with a production label; a runner list that cannot be read.
reset
runners repo-runners 3 "self-hosted pool-win-heavy" "self-hosted pool-ubuntu-light" "self-hosted pool-ubuntu-heavy production"
pick
refused "a pool runner with a production label"
says "a pool runner with a production label" error "1 runner(s) in the repository runner list carry a pool label and a prod label"
pick POOL_MODE=ubuntu
refused "a production pool runner, pinned ubuntu"
pick POOL_MODE=pool
refused "a production pool runner, mode pool"
runners repo-runners 2 "self-hosted Linux X64 pool-ubuntu-heavy" "self-hosted Linux X64 Prod-Deploy"
pick
want "a production runner without a pool label" ubuntu
runners repo-runners 1 "self-hosted POOL-WIN-LIGHT myprodbox"
pick
refused "labels compare without case, prod anywhere in a label"
reset
runners repo-runners 0
pick
want "no repository runner at all" ubuntu
runners repo-runners 5 "self-hosted pool-win-heavy"
pick
refused "an incomplete runner list"
says "an incomplete runner list" error "the repository runner list unreadable: incomplete (1 of 5 runners)"
pick POOL_MODE=ubuntu
refused "an incomplete runner list, pinned ubuntu"
printf 'not json' > "$tmp/repo-runners.body"
pick
refused "an unreadable runner list"
says "an unreadable runner list" error "the repository runner list unreadable: response is not json"
printf '{"total_count":1,"runners":[{"name":"x"}]}' > "$tmp/repo-runners.body"
pick
refused "a runner without labels"
reset
http repo-runners 403
pick
refused "the runner list returns 403"
says "the runner list returns 403" error "the repository runner list unreadable: request failed (HTTP 403)"
http repo-runners fail
pick POOL_MODE=win
refused "the runner list request fails, pinned win"
# The runner group of the repository (org): always read; without a valid
# runner-group-id the step fails, with no lookup.
reset
pick POOL_RUNNER_GROUP_ID=42
want "group runners read and clean" ubuntu
grep -qxF 'https://api.github.com/orgs/example-org/actions/runner-groups/42/runners?per_page=100&page=1' "$tmp/urls" ||
  fail "no group lookup: $(cat "$tmp/urls")"
runners group-runners 2 "self-hosted pool-ubuntu-heavy" "self-hosted pool-ubuntu-light prod"
pick POOL_RUNNER_GROUP_ID=42
refused "a production pool runner in the group"
says "group prod" error "1 runner(s) in the runner group 42 list carry a pool label and a prod label"
pick --no-group
refused "runner-group-id left out"
says "runner-group-id left out" error "pool-pick: auto fails: runner-group-id is empty: the runner group cannot be checked"
grep -qF "auto fails: runner-group-id is empty" "$tmp/summary" || fail "left out: not in the summary"
no_lookup "runner-group-id left out"
runners group-runners 1 "self-hosted pool-ubuntu-heavy"
for mode in auto pool ubuntu win; do
  pick POOL_RUNNER_GROUP_ID= POOL_MODE=$mode
  refused "runner-group-id empty, mode $mode"
  says "runner-group-id empty, mode $mode" error "fails: runner-group-id is empty"
  no_lookup "runner-group-id empty, mode $mode"
done
for bad in 12a 0 -1 4.2 ' 42x' "$(printf '42\n::error::x')"; do
  pick POOL_RUNNER_GROUP_ID="$bad"
  refused "runner-group-id '$bad'"
  says "runner-group-id '$bad'" error "is not a positive integer: the runner group cannot be checked"
  no_lookup "runner-group-id '$bad'"
done
grep -qF "is not a positive integer" "$tmp/summary" || fail "bad id: the reason is not in the summary"
pick --no-group GITHUB_EVENT_NAME=pull_request POOL_PR_HEAD_REPO=someone/example-app
refused "untrusted without runner-group-id"
says "untrusted without runner-group-id" error "untrusted run: the pull request head repo"
no_lookup "untrusted without runner-group-id"
reset
http group-runners 404
pick POOL_RUNNER_GROUP_ID=42 POOL_MODE=ubuntu
refused "the group list cannot be read"
says "the group list cannot be read" error "the runner group 42 list unreadable: request failed (HTTP 404)"
reset
runners group-runners 3 "self-hosted pool-ubuntu-heavy"
pick POOL_RUNNER_GROUP_ID=42
refused "an incomplete group list"
# Pages: 150 runners, 100 per page.
reset
args=()
for _ in $(seq 100); do args+=("self-hosted pool-win-heavy"); done
runners repo-runners 150 "${args[@]}"
runners repo-runners.p2 150 "${args[@]:0:50}"
pick
want "150 runners on two pages" ubuntu
grep -qxF 'https://api.github.com/repos/example-org/example-app/actions/runners?per_page=100&page=2' "$tmp/urls" ||
  fail "page 2 not read: $(cat "$tmp/urls")"
runners repo-runners.p2 150 "${args[@]:0:49}" "self-hosted pool-ubuntu-heavy prod"
pick
refused "a production pool runner on page 2"
runners repo-runners.p2 150
pick
refused "page 2 comes back empty"
says "pages" error "incomplete (100 of 150 runners)"
rm "$tmp/repo-runners.p2.body"
pick
refused "page 2 cannot be read"
says "page 2" error "the repository runner list unreadable: request failed (HTTP 404)"
rm -f "$tmp/repo-runners.p2.status"

### Rule 5: candidates.
reset
var ubuntu status-valid-ubuntu-accepting.json 120 'repos=["example-app"]'
var win status-valid-win-accepting.json 121
pick
want "120 s old is fresh, 121 s is offline" ubuntu
var ubuntu status-valid-ubuntu-accepting.json 121 'repos=["example-app"]'
pick
want "both offline: waits on prefer ubuntu" ubuntu
says "both offline" warning "pool-pick: auto picks ubuntu: no pool host is accepting (win: offline (status 121s old); ubuntu: offline (status 121s old)): waits on ubuntu"
[[ "$heavy" == '"pool-ubuntu-heavy"' && "$light" == '"pool-ubuntu-light"' ]] || fail "both offline: runs_on $(cat "$tmp/out")"
pick POOL_PREFER=win
want "both offline: waits on prefer win" win
[[ "$heavy" == '"pool-win-heavy"' && "$light" == '"pool-win-light"' ]] || fail "both offline, prefer win: runs_on $(cat "$tmp/out")"
pick POOL_CLASSES=light
want "both offline, light only" ubuntu
pick POOL_SPLIT_HEAVY=true POOL_HEAVY_JOBS=2
want "both offline, split-heavy: every heavy job waits on prefer" ubuntu
[[ "$heavy_jobs_out" == '["pool-ubuntu-heavy","pool-ubuntu-heavy"]' && "$heavy_runners" == '["ubuntu","ubuntu"]' ]] ||
  fail "both offline, split-heavy: $(cat "$tmp/out")"
reset
var ubuntu status-valid-ubuntu-draining.json 10 'repos=["example-app"]'
var win status-valid-win-held.json 10
pick
want "held and draining: waits on prefer" ubuntu
says "held and draining" warning "win: held; ubuntu: draining"
var win status-valid-win-paused.json 500
pick
want "paused and offline: waits on prefer" ubuntu
says "paused and offline" warning "win: offline (status 500s old), paused"
grep -q '^pool-pick detail: win state=paused age=500s listed=yes .* reason=guard layer 1: avail 3920 MB < 4000 MB$' <<<"$out" ||
  fail "the host's own reason is not in the log"$'\n'"$out"
grep -qF 'reason=guard layer 1' "$tmp/summary" || fail "the host's own reason is not in the summary"
reset
var ubuntu status-valid-ubuntu-accepting.json 10
pick
want "ubuntu does not list the repository, win is full" win
says "ubuntu does not list the repository" notice "pool full, queued on win"
var win status-valid-win-accepting.json 10 'repos=["pool-canary","EXAMPLE-APP"]'
pick
want "repos compare without case" win
var win status-valid-win-accepting.json 10 'repos=["pool-canary"]'
pick
refused "no host lists the repository (no runner registered)"
says "no host lists the repository" error "win: repo not in repos; ubuntu: repo not in repos"
reset
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.light.slots=0' 'classes.light.busy=0'
pick
want "ubuntu has no light slot, win is full" win
pick POOL_CLASSES=heavy
want "a heavy-only workflow does not need a light slot" ubuntu
var win status-valid-win-accepting.json 10 'classes.heavy.slots=0' 'classes.heavy.busy=0'
pick
want "no heavy slot on win now, no light slot on ubuntu" win
says "no heavy slot on win" warning "no pool host is accepting (win: no heavy slot; ubuntu: no light slot): waits on win"
var win status-valid-win-accepting.json 10 'classes.light.slots=0' 'classes.light.busy=0'
pick
refused "no light slot anywhere: the light jobs would never start" "no pool host serves the run: win: no light slot; ubuntu: no light slot"
grep -q '^pool-pick detail: ubuntu state=accepting ' <<<"$out" || fail "a refusal without the hosts' detail lines"$'\n'"$out"
grep -q '^    pool-pick detail: win state=accepting ' "$tmp/summary" || fail "a refusal's summary has no detail lines"
var win status-valid-win-accepting.json 10 'classes.heavy.slots=0' 'classes.heavy.busy=0'
pick POOL_CLASSES=light
want "a light-only workflow" win
says "a light-only workflow" notice "win has 1 free light slot(s)"

### Rule 7, no candidate: prefer whenever it can serve the run, then the hosts order.
# prefer win has 0 heavy slots now (an xl job borrows them), the other host is
# offline with heavy slots: the jobs wait on win.
reset
var ubuntu status-valid-ubuntu-accepting.json 500 'repos=["example-app"]'
for state in accepting paused held draining; do
  var win status-valid-win-accepting.json 10 "state=\"$state\"" 'classes.heavy.slots=0' 'classes.heavy.busy=0'
  for mode in auto pool; do
    pick POOL_PREFER=win POOL_MODE=$mode
    want "prefer win $state with its heavy slots lent, ubuntu offline, mode $mode" win
    says "prefer win $state, mode $mode" warning "): waits on win"
    [[ "$heavy" == '"pool-win-heavy"' && "$light" == '"pool-win-light"' ]] || fail "prefer win $state: runs_on $(cat "$tmp/out")"
  done
done
var win status-valid-win-accepting.json 10 'classes.heavy.slots=0' 'classes.heavy.busy=0'
pick POOL_PREFER=win POOL_SPLIT_HEAVY=true POOL_HEAVY_JOBS=2
want "prefer win with its heavy slots lent, split-heavy" win
[[ "$heavy_runners" == '["win","win"]' ]] || fail "prefer win lent, split-heavy: $heavy_runners"
# The other way round: prefer ubuntu is offline itself, so it is where the jobs wait.
pick POOL_PREFER=ubuntu
want "prefer ubuntu offline, win's heavy slots lent" ubuntu
# A prefer that cannot serve the run: the first of hosts that can.
for patch in 'repos=["pool-canary"]' 'classes.light.slots=0'; do
  var win status-valid-win-accepting.json 10 'classes.heavy.slots=0' 'classes.heavy.busy=0' "$patch"
  for mode in auto pool; do
    pick POOL_PREFER=win POOL_MODE=$mode
    want "prefer win cannot serve the run ($patch), mode $mode" ubuntu
    says "prefer win cannot serve ($patch), mode $mode" warning "): waits on ubuntu"
  done
done
var win status-valid-win-paused.json 10 'classes.heavy.slots=0' 'classes.heavy.busy=0'
var ubuntu2 status-valid-ubuntu-accepting.json 500 'host="ubuntu2"' 'repos=["example-app"]'
var ubuntu status-valid-ubuntu-accepting.json 10
pick POOL_HOSTS=win,ubuntu2,ubuntu POOL_PREFER=ubuntu
want "prefer ubuntu does not list the repository: win, first of hosts" win
pick POOL_HOSTS=ubuntu2,win,ubuntu POOL_PREFER=ubuntu
want "prefer ubuntu does not list the repository: ubuntu2, first of hosts" ubuntu2
rm -f "$tmp/var-ubuntu2.body"

### Rule 6: auto chooses the most free heavy slots; a tie goes to prefer (ubuntu).
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=3'
pick
want "ubuntu 2 free, win 2 free: tie to ubuntu" ubuntu
pick POOL_PREFER=win
want "tie to prefer win" win
var win status-valid-win-accepting.json 10 'classes.heavy.slots=4'
pick
want "win has more free heavy slots" win
says "win has more" notice "win has 3 free heavy slot(s)"
# Full: queue on the smallest backlog, however long.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.queued=2'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=1'
pick
want "full: ubuntu has 1 waiting, win 2" ubuntu
says "full" notice "pool full, queued on ubuntu (2 job(s) waiting, this run included)"
pick POOL_MAX_BACKLOG=0
want "full, max-backlog 0 is ignored: still queues" ubuntu
says "full, max-backlog 0" notice "pool full, queued on ubuntu (2 job(s) waiting, this run included)"
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=2'
pick
want "full: tie in backlog goes to ubuntu" ubuntu
pick POOL_PREFER=win
want "full: tie in backlog goes to prefer win" win
var win status-valid-win-accepting.json 10
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2'
pick
want "full, nobody waiting yet: tie to ubuntu" ubuntu

### Rule 6, fill prefer: prefer takes the run while it has a free main-class slot.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2'
pick POOL_FILL=prefer POOL_PREFER=win
want "fill prefer: win 1 free, ubuntu 2 free" win
says "fill prefer win free" notice "pool-pick: auto picks win: win has 1 free heavy slot(s) (fill prefer)"
[[ "$reason" == "win has 1 free heavy slot(s) (fill prefer)" ]] || fail "fill prefer: reason output '$reason'"
pick POOL_FILL=prefer POOL_PREFER=win POOL_MODE=pool
want "fill prefer, mode pool: win 1 free, ubuntu 2 free" win
says "fill prefer mode pool" notice "pool-pick: pool picks win: win has 1 free heavy slot(s) (fill prefer)"
pick POOL_PREFER=win
want "fill unset: win 1 free, ubuntu 2 free spreads to ubuntu" ubuntu
says "fill unset" notice "pool-pick: auto picks ubuntu: ubuntu has 2 free heavy slot(s)"
pick POOL_FILL=spread POOL_PREFER=win
want "fill spread: win 1 free, ubuntu 2 free spreads to ubuntu" ubuntu
[[ "$reason" == "ubuntu has 2 free heavy slot(s)" ]] || fail "fill spread: reason output '$reason'"
pick POOL_FILL=prefer
want "fill prefer with the default prefer ubuntu" ubuntu
says "fill prefer default" notice "ubuntu has 2 free heavy slot(s) (fill prefer)"
pick POOL_FILL=prefer POOL_PREFER=win POOL_MODE=ubuntu
want "fill prefer does not move a pinned host" ubuntu
says "fill prefer pinned" notice "pinned to ubuntu (2 free heavy slot(s))"
pick POOL_FILL=prefer POOL_PREFER=win POOL_CLASSES=light
want "fill prefer, light only: win 1 free light" win
says "fill prefer light" notice "win has 1 free light slot(s) (fill prefer)"
# win full, ubuntu free: the most free slots, as with spread.
reset
pick POOL_FILL=prefer POOL_PREFER=win
want "fill prefer: win full, ubuntu free" ubuntu
[[ "$reason" == "ubuntu has 2 free heavy slot(s)" ]] || fail "fill prefer, win full: reason output '$reason'"
# Both full: the smallest backlog.
var win status-valid-win-accepting.json 10 'classes.heavy.queued=1'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2'
pick POOL_FILL=prefer POOL_PREFER=win
want "fill prefer, full: ubuntu 0 waiting, win 1" ubuntu
says "fill prefer full" notice "pool full, queued on ubuntu (1 job(s) waiting, this run included)"
# A backlog tie goes to prefer.
var win status-valid-win-accepting.json 10
pick POOL_FILL=prefer POOL_PREFER=win
want "fill prefer, full, backlog tie" win
says "fill prefer backlog tie" notice "pool full, queued on win (1 job(s) waiting, this run included)"
# win not a candidate: not accepting, stale or not listing the repository.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=3' 'state="held"'
pick POOL_FILL=prefer POOL_PREFER=win
want "fill prefer: win held with room" ubuntu
says "fill prefer win held" notice "ubuntu has 2 free heavy slot(s)"
var win status-valid-win-accepting.json 10 'classes.heavy.slots=3' 'state="paused"'
pick POOL_FILL=prefer POOL_PREFER=win
want "fill prefer: win paused with room" ubuntu
var win status-valid-win-accepting.json 121 'classes.heavy.slots=3'
pick POOL_FILL=prefer POOL_PREFER=win
want "fill prefer: win stale with room" ubuntu
var win status-valid-win-accepting.json 10 'classes.heavy.slots=3' 'repos=["pool-canary"]'
pick POOL_FILL=prefer POOL_PREFER=win
want "fill prefer: win does not list the repository" ubuntu
# An unknown fill fails before anything is read.
for bad in Prefer most spread,prefer fill; do
  pick POOL_FILL="$bad"
  cases=$((cases + 1))
  [[ "$code" == 1 && -z "$got" ]] || fail "fill $bad was accepted: exit $code, runner '$got'"
  grep -q '^::error title=pool-pick::fill must be unset, spread or prefer' <<<"$out" || fail "fill $bad: no error"$'\n'"$out"
  no_lookup "fill $bad"
done

### Rule 6, slowdown: the smallest finish = ceil((busy + queued + heavy-jobs) / slots) x factor.
# wantr CASE RUNNER REASON: want, and the reason output is exactly REASON.
wantr() {
  want "$1" "$2"
  [[ "$reason" == "$3" ]] || fail "$1: reason '$reason', want '$3'"
}
# The overflow examples: slots 2, heavy-jobs 9, ubuntu 2.2 times slower and idle.
sd=(POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9 POOL_PREFER=win)
reset
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]'
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=0'
pick "${sd[@]}"
wantr "slowdown: win idle" win "win finish 5.0 < ubuntu 11.0 (slowdown)"
says "slowdown: win idle" notice "pool-pick: auto picks win: win finish 5.0 < ubuntu 11.0 (slowdown)"
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2'
pick "${sd[@]}"
wantr "slowdown: win busy 2" win "win finish 6.0 < ubuntu 11.0 (slowdown)"
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=9'
pick "${sd[@]}"
wantr "slowdown: win busy 2, queued 9" win "win finish 10.0 < ubuntu 11.0 (slowdown)"
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=16'
pick "${sd[@]}"
wantr "slowdown: win busy 2, queued 16 overflows" ubuntu "ubuntu finish 11.0 < win 14.0 (slowdown)"
says "slowdown overflow" notice "pool-pick: auto picks ubuntu: ubuntu finish 11.0 < win 14.0 (slowdown)"
[[ "$heavy" == '"pool-ubuntu-heavy"' && "$light" == '"pool-ubuntu-light"' ]] || fail "slowdown overflow: runs_on $(cat "$tmp/out")"
# ubuntu already runs a 9-job run (busy 2, queued 7): win overflows at a backlog of 30.
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=7'
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=27'
pick "${sd[@]}"
wantr "slowdown: ubuntu busy with 9, win backlog 29" win "win finish 19.0 < ubuntu 19.8 (slowdown)"
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=28'
pick "${sd[@]}"
wantr "slowdown: ubuntu busy with 9, win backlog 30" ubuntu "ubuntu finish 19.8 < win 20.0 (slowdown)"
# A tie goes to prefer, compared exactly (5 x 2.2 is 11, not 11.000000000000002).
reset
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]'
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=10'
pick POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9 POOL_PREFER=win
wantr "slowdown tie to prefer win" win "win finish 11.0 = ubuntu 11.0 (slowdown)"
pick POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9
wantr "slowdown tie to the default prefer ubuntu" ubuntu "ubuntu finish 11.0 = win 11.0 (slowdown)"
# heavy-jobs defaults to 1; a factor shows its decimals; a host not listed is 1.0.
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2'
pick POOL_SLOWDOWN=ubuntu=2.2
wantr "slowdown, heavy-jobs empty is 1" win "win finish 2.0 < ubuntu 2.2 (slowdown)"
pick POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=1
wantr "slowdown, heavy-jobs 1" win "win finish 2.0 < ubuntu 2.2 (slowdown)"
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=0'
pick POOL_SLOWDOWN=ubuntu=1.25 POOL_HEAVY_JOBS=5
wantr "slowdown, two decimals" win "win finish 3.0 < ubuntu 3.75 (slowdown)"
pick POOL_SLOWDOWN='win=1.5 , ubuntu=1.25' POOL_HEAVY_JOBS=5
wantr "slowdown, both hosts listed, spaces" ubuntu "ubuntu finish 3.75 < win 4.5 (slowdown)"
pick POOL_SLOWDOWN=ubuntu=10 POOL_HEAVY_JOBS=1
wantr "slowdown, factor 10" win "win finish 1.0 < ubuntu 10.0 (slowdown)"
pick POOL_SLOWDOWN=ubuntu=1.0 POOL_HEAVY_JOBS=1
wantr "slowdown, factor 1.0: a tie to prefer ubuntu" ubuntu "ubuntu finish 1.0 = win 1.0 (slowdown)"
# slowdown replaces fill: prefer ubuntu with free slots still loses on finish.
pick POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9 POOL_FILL=prefer
wantr "slowdown replaces fill prefer" win "win finish 5.0 < ubuntu 11.0 (slowdown)"
pick POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9 POOL_MODE=pool
wantr "slowdown, mode pool" win "win finish 5.0 < ubuntu 11.0 (slowdown)"
# A third host: every finish in the reason, best first.
var ubuntu2 status-valid-ubuntu-accepting.json 10 'host="ubuntu2"' 'repos=["example-app"]'
pick POOL_HOSTS=win,ubuntu,ubuntu2 POOL_SLOWDOWN=ubuntu=2.2,ubuntu2=3 POOL_HEAVY_JOBS=9
wantr "slowdown, three hosts" win "win finish 5.0 < ubuntu 11.0 < ubuntu2 15.0 (slowdown)"
rm -f "$tmp/var-ubuntu2.body"
# The main class is light for a light-only workflow.
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.light.busy=1'
pick POOL_CLASSES=light POOL_SLOWDOWN=ubuntu=2.2
wantr "slowdown, light only" win "win finish 1.0 < ubuntu 2.2 (slowdown)"
# Every candidate full: the smallest finish still takes the run.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=3'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2'
pick POOL_SLOWDOWN=ubuntu=2.2
wantr "slowdown, full" win "win finish 3.0 < ubuntu 4.4 (slowdown)"
# The other rules stay: candidates, pinned hosts, no candidate.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=0' 'state="held"'
pick POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9
wantr "slowdown: win held is not a candidate" ubuntu "ubuntu finish 11.0 (slowdown)"
var win status-valid-win-accepting.json 121 'classes.heavy.slots=2' 'classes.heavy.busy=0'
pick POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9
wantr "slowdown: win stale is not a candidate" ubuntu "ubuntu finish 11.0 (slowdown)"
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=16'
var ubuntu status-valid-ubuntu-accepting.json 10
pick POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9
wantr "slowdown: ubuntu does not list the repository" win "win finish 14.0 (slowdown)"
pick POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9 POOL_MODE=ubuntu
refused "slowdown does not move a pinned host" "pinned host ubuntu: repo not in repos: the jobs would never start"
var win status-valid-win-accepting.json 10 'repos=["pool-canary"]'
pick POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9
refused "slowdown, no candidate"
says "slowdown, no candidate" error "no pool host serves the run: win: repo not in repos; ubuntu: repo not in repos"
reset
pick POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9 POOL_MODE=win
wantr "slowdown, pinned win" win "pinned to win (0 free heavy slot(s))"
pick POOL_SLOWDOWN=ubuntu=2.2 GITHUB_ACTOR='dependabot[bot]'
refused "slowdown, untrusted"
no_lookup "slowdown, untrusted"
# Without slowdown heavy-jobs changes nothing: the v0.13.0 picks and reasons.
reset
pick POOL_HEAVY_JOBS=9
wantr "heavy-jobs without slowdown" ubuntu "ubuntu has 2 free heavy slot(s)"
pick POOL_SLOWDOWN= POOL_HEAVY_JOBS=9 POOL_FILL=prefer POOL_PREFER=win
wantr "heavy-jobs without slowdown, fill prefer, win full" ubuntu "ubuntu has 2 free heavy slot(s)"
# A malformed slowdown or heavy-jobs fails before anything is read.
for bad in ubuntu ubuntu= =2 ubuntu=0.5 ubuntu=0.99 ubuntu=10.01 ubuntu=11 ubuntu=2.234 ubuntu=2. ubuntu=.5 \
  ubuntu=1e1 ubuntu=nan ubuntu=-2 ubuntu=+2 'ubuntu=2,' ',ubuntu=2' ubuntu:2 'ubuntu=2;win=1' ubuntu=2.2,ubuntu=3 \
  mac=2,mac=3 mac=0.5 Ubuntu=2 github=2 auto=2 pool=2 'ubuntu=2 2' ubuntu=２; do
  pick POOL_SLOWDOWN="$bad" POOL_HEAVY_JOBS=9
  cases=$((cases + 1))
  [[ "$code" == 1 && -z "$got" ]] || fail "slowdown '$bad' was accepted: exit $code, runner '$got'"
  grep -qF '::error title=pool-pick::slowdown must be empty or <host>=<factor>[,<host>=<factor>...] with each host a distinct valid host id (not auto, pool or github)' <<<"$out" ||
    fail "slowdown '$bad': no slowdown error"$'\n'"$out"
  no_lookup "slowdown '$bad'"
done
# A valid host id in slowdown that is not in hosts is ignored with a warning (not an error).
reset
pick POOL_SLOWDOWN=mac=2 POOL_HEAVY_JOBS=9
wantr "slowdown unknown host warns and falls back to fill" ubuntu "ubuntu has 2 free heavy slot(s)"
grep -q '^::warning title=pool-pick::slowdown host mac is not in hosts (win, ubuntu); ignoring$' <<<"$out" ||
  fail "slowdown unknown host: no warning"$'\n'"$out"
[[ "$heavy_slowdown" == "1.0" ]] || fail "slowdown unknown host: heavy_slowdown '$heavy_slowdown'"
pick POOL_HOSTS=win POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=4
wantr "slowdown unknown host on single-host rollback" win "pool full, queued on win (1 job(s) waiting, this run included)"
grep -q '^::warning title=pool-pick::slowdown host ubuntu is not in hosts (win); ignoring$' <<<"$out" ||
  fail "slowdown rollback: no warning"$'\n'"$out"
[[ "$heavy_slowdown" == "1.0" ]] || fail "slowdown rollback: heavy_slowdown '$heavy_slowdown'"
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=0'
pick POOL_SLOWDOWN=ubuntu=2.2,mac=3 POOL_HEAVY_JOBS=9 POOL_PREFER=win
wantr "slowdown mix of known and unknown host" win "win finish 5.0 < ubuntu 11.0 (slowdown)"
grep -q '^::warning title=pool-pick::slowdown host mac is not in hosts (win, ubuntu); ignoring$' <<<"$out" ||
  fail "slowdown mix: no warning"$'\n'"$out"
[[ "$heavy_slowdown" == "1.0" ]] || fail "slowdown mix: heavy_slowdown '$heavy_slowdown'"
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=16'
pick POOL_SLOWDOWN=ubuntu=2.2,mac=3 POOL_HEAVY_JOBS=9 POOL_PREFER=win
wantr "slowdown mix picks ubuntu" ubuntu "ubuntu finish 11.0 < win 14.0 (slowdown)"
[[ "$heavy_slowdown" == "2.2" ]] || fail "slowdown mix ubuntu: heavy_slowdown '$heavy_slowdown'"
pick POOL_SLOWDOWN=mac=2,linux=3
want "slowdown two unknown hosts warn twice" ubuntu
grep -q '^::warning title=pool-pick::slowdown host mac is not in hosts (win, ubuntu); ignoring$' <<<"$out" ||
  fail "slowdown two unknown hosts: no mac warning"$'\n'"$out"
grep -q '^::warning title=pool-pick::slowdown host linux is not in hosts (win, ubuntu); ignoring$' <<<"$out" ||
  fail "slowdown two unknown hosts: no linux warning"$'\n'"$out"
for bad in 0 -1 1.5 nine 01 1234567 ' 9x' ９; do
  pick POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS="$bad"
  cases=$((cases + 1))
  [[ "$code" == 1 && -z "$got" ]] || fail "heavy-jobs '$bad' was accepted: exit $code, runner '$got'"
  grep -qF '::error title=pool-pick::heavy-jobs must be empty or a positive integer' <<<"$out" ||
    fail "heavy-jobs '$bad': no heavy-jobs error"$'\n'"$out"
  no_lookup "heavy-jobs '$bad'"
done

### Rule 7: fixed modes.
reset
pick POOL_MODE=win
want "pinned win, fresh and accepting" win
says "pinned win" notice "pool-pick: win picks win: pinned to win (0 free heavy slot(s))"
[[ "$heavy" == '"pool-win-heavy"' && "$light" == '"pool-win-light"' ]] || fail "runs_on for win: $(cat "$tmp/out")"
grep -c POOL_STATUS_ "$tmp/urls" | grep -qx 1 || fail "pinned win read more than its own status"
var win status-valid-win-held.json 4000
pick POOL_MODE=win
want "pinned win, held and offline: waits" win
says "pinned win held" warning "pinned to win, offline (status 4000s old), held: the jobs wait for it"
[[ "$light" == '"pool-win-light"' ]] || fail "pinned win offline: runs_on_light $light"
var win status-valid-win-accepting.json 10 'repos=["pool-canary"]'
pick POOL_MODE=win
refused "pinned win, repository not listed"
says "pinned win not listed" error "pinned host win: repo not in repos"
var win status-valid-win-accepting.json 10 'classes.light.slots=0'
pick POOL_MODE=win
refused "pinned win, no light slot" "pinned host win: no light slot: the jobs would never start"
pick POOL_MODE=win POOL_CLASSES=heavy
want "pinned win, heavy only" win
var win status-valid-win-accepting.json 10 'classes.heavy.slots=0' 'classes.heavy.busy=0'
pick POOL_MODE=win
want "pinned win, heavy slots lent to an xl job: waits" win
says "pinned win, no heavy slot now" warning "pinned to win, no heavy slot: the jobs wait for it"
# pool: the accepting hosts first, else prefer, else the first that can.
reset
pick POOL_MODE=pool
want "mode pool, both accepting" ubuntu
var ubuntu status-valid-ubuntu-accepting.json 600 'repos=["example-app"]'
pick POOL_MODE=pool
want "mode pool, ubuntu offline, win accepting" win
var win status-valid-win-accepting.json 600
pick POOL_MODE=pool
want "mode pool, both offline: prefer ubuntu" ubuntu
says "mode pool both offline" warning "pool-pick: pool picks ubuntu: no pool host is accepting (win: offline (status 600s old); ubuntu: offline (status 600s old)): waits on ubuntu"
pick POOL_MODE=pool POOL_PREFER=win
want "mode pool, both offline: prefer win" win
var ubuntu status-valid-ubuntu-accepting.json 600
pick POOL_MODE=pool
want "mode pool, both offline, ubuntu does not list the repository" win
var win status-valid-win-held.json 10 'repos=["pool-canary"]'
pick POOL_MODE=pool
refused "mode pool, no host lists the repository"
says "mode pool no host" error "no pool host serves the run: win: repo not in repos, held; ubuntu: repo not in repos, offline (status 600s old)"

### Host ids: the defaults (hosts win,ubuntu, prefer ubuntu) and the switch from pc,srv.
reset
pick
want "default hosts" ubuntu
grep -c POOL_STATUS_ "$tmp/urls" | grep -qx 2 || fail "default hosts: not two status reads: $(cat "$tmp/urls")"
grep -qE 'POOL_STATUS_(PC|SRV)$' "$tmp/urls" && fail "default hosts read an old id: $(cat "$tmp/urls")"
pick POOL_HOSTS=win,ubuntu
want "hosts win,ubuntu set explicitly" ubuntu
[[ "$heavy" == '"pool-ubuntu-heavy"' && "$light" == '"pool-ubuntu-light"' ]] || fail "runs_on for ubuntu: $(cat "$tmp/out")"
var win status-valid-win-accepting.json 10 'classes.heavy.slots=3'
pick
want "default prefer ubuntu wins a tie" ubuntu
pick POOL_HOSTS=ubuntu,win
want "default prefer ubuntu, whatever the hosts order" ubuntu
pick POOL_HOSTS=win,ubuntu POOL_PREFER=win
want "prefer win set explicitly wins a tie" win
pick POOL_HOSTS=win
want "hosts win alone: prefer is win" win
var ubuntu2 status-valid-ubuntu-accepting.json 10 'host="ubuntu2"' 'repos=["example-app"]'
pick POOL_HOSTS=win,ubuntu2
want "hosts without ubuntu: a tie goes to the first host" win
# Halfway through the rename one host still publishes its old id: hosts pc,ubuntu.
reset
var pc status-valid-win-accepting.json 10 'host="pc"'
pick POOL_HOSTS=pc,ubuntu
want "hosts pc,ubuntu: auto" ubuntu
diff <(grep POOL_STATUS_ "$tmp/urls") <(printf '%s\n' \
  https://api.github.com/repos/example-org/pool-status/actions/variables/POOL_STATUS_PC \
  https://api.github.com/repos/example-org/pool-status/actions/variables/POOL_STATUS_UBUNTU) ||
  fail "hosts pc,ubuntu: wrong status reads"
pick POOL_HOSTS=pc,ubuntu POOL_MODE=pc
want "hosts pc,ubuntu: pinned pc" pc
[[ "$heavy" == '"pool-pc-heavy"' && "$light" == '"pool-pc-light"' ]] || fail "runs_on for pc: $(cat "$tmp/out")"
var pc status-valid-win-accepting.json 10 'host="pc"' 'classes.heavy.slots=2'
pick POOL_HOSTS=pc,ubuntu POOL_PREFER=pc POOL_FILL=prefer
want "hosts pc,ubuntu: fill prefer pc" pc
says "hosts pc,ubuntu fill prefer" notice "pool-pick: auto picks pc: pc has 1 free heavy slot(s) (fill prefer)"
pick POOL_HOSTS=pc,ubuntu POOL_MODE=win
cases=$((cases + 1))
[[ "$code" == 1 && -z "$got" ]] || fail "hosts pc,ubuntu: mode win was accepted: exit $code, runner '$got'"
grep -qF '::error title=pool-pick::mode must be unset, auto, pool or one of pc, ubuntu' <<<"$out" ||
  fail "hosts pc,ubuntu, mode win: no error"$'\n'"$out"
var pc status-valid-win-accepting.json 10
pick POOL_HOSTS=pc,ubuntu
refused "hosts pc,ubuntu: a pc variable that still says win"
says "pc variable says win" error "pc status names another host"
rm -f "$tmp/var-pc.body" "$tmp/var-ubuntu2.body"

### Annotation data is escaped; outputs stay on one line.
reset
var win status-valid-win-paused.json 10 'reason="100%\nwarning ::error::x"'
pick POOL_MODE=win
want "a host reason with a newline and %" win
grep -q '^::error' <<<"$out" && fail "a host reason injected a workflow command"
grep -qF 'reason=100% warning ::error::x' <<<"$out" || fail "the host reason is not on one line"$'\n'"$out"
pick GITHUB_EVENT_NAME=pull_request POOL_PR_HEAD_REPO=$'evil/r\n::error::x%'
refused "a head repo with a newline and %"
says "escaped" error "(evil/r ::error::x%25)"
pick
[[ "$(grep -c '' "$tmp/out")" == 7 ]] || fail "GITHUB_OUTPUT is not seven lines: $(cat "$tmp/out")"

### Rule 8: the fast lane. The mark fixtures are copies of the format's own
# examples (README.md), read at a time inside their window (18 Dec 12:00 UTC).
# mark FIXTURE [PATH=JSON ...]: the POOL_FAST_LANE variable with the fixture's
# value, patched like var; mark_value TEXT: a value as it is.
mark() {
  local fixture="$1"
  shift
  python3 -I - "$fixtures/$fixture" "$tmp/mark.body" "$@" <<'PY'
import json, sys
src, dst, patches = sys.argv[1], sys.argv[2], sys.argv[3:]
text = open(src, encoding="utf-8").read().strip()
if patches:
    doc = json.loads(text)
    for patch in patches:
        path, _, value = patch.partition("=")
        if value == "DELETE":
            del doc[path]
        else:
            doc[path] = json.loads(value)
    text = json.dumps(doc, ensure_ascii=False)
json.dump({"name": "POOL_FAST_LANE", "value": text, "created_at": "2026-12-18T10:00:00Z",
           "updated_at": "2026-12-18T10:00:00Z"}, open(dst, "w", encoding="utf-8"), ensure_ascii=False)
PY
  rm -f "$tmp/mark.status"
}
mark_value() {
  python3 -I -c 'import json,sys; json.dump({"name":"POOL_FAST_LANE","value":sys.argv[1],"updated_at":"2026-12-18T10:00:00Z"},open(sys.argv[2],"w"))' \
    "$1" "$tmp/mark.body"
  rm -f "$tmp/mark.status"
}
# The fast world: win serves the fast label and is full (5 busy, 3 queued),
# ubuntu has 2 free heavy slots, the mark is fast-lane-valid.json.
fast_reset() {
  reset
  var win status-valid-win-fast.json 10
  mark fast-lane-valid.json
}
marked=(GITHUB_REF_NAME=feat/urgent-fix)
# fast CASE: the run went to win with the fast label; light keeps its label.
fast() {
  want "$1" win
  [[ "$heavy" == '"pool-win-heavy-fast"' && "$light" == '"pool-win-light"' ]] ||
    fail "$1: runs_on $(cat "$tmp/out")"
  says "$1" notice "pool-pick: "
  grep -qxF 'pool-pick fast lane: marked until 2026-12-19T10:00:00Z: runs_on_heavy is pool-win-heavy-fast' <<<"$out" ||
    fail "$1: no fast lane line"$'\n'"$out"
}
# plain CASE RUNNER: RUNNER with its ordinary labels.
plain() {
  want "$1" "$2"
  [[ "$heavy" == "\"pool-$2-heavy\"" && "$light" == "\"pool-$2-light\"" ]] || fail "$1: runs_on $(cat "$tmp/out")"
}
read_mark_once() {
  [[ "$(grep -c '/actions/variables/POOL_FAST_LANE$' "$tmp/urls")" == 1 ]] || fail "$1: POOL_FAST_LANE not read once: $(cat "$tmp/urls")"
}
no_mark_read() {
  ! grep -q POOL_FAST_LANE "$tmp/urls" || fail "$1: POOL_FAST_LANE was read: $(cat "$tmp/urls")"
  ! grep -q '^pool-pick fast lane:' <<<"$out" || fail "$1: a fast lane line without a read"$'\n'"$out"
}
# lane CASE TEXT: the fast lane line says TEXT and the ordinary label was kept.
lane() {
  grep -qxF "pool-pick fast lane: $2: the ordinary label" <<<"$out" || fail "$1: fast lane line is not '$2'"$'\n'"$out"
  grep -qxF "    pool-pick fast lane: $2: the ordinary label" "$tmp/summary" || fail "$1: fast lane line not in the summary"
}
# unsaid CASE: the words of said are in no log line, output or summary.
unsaid() {
  ! grep -qF -- "$2" <<<"$out" || fail "$1: said was printed"$'\n'"$out"
  ! grep -qF -- "$2" "$tmp/out" "$tmp/summary" || fail "$1: said reached the outputs or the summary"
}
fake_date="Fri, 18 Dec 2026 12:00:00 GMT"

# The marked run takes win's fast label although win is full and ubuntu has room.
fast_reset
pick "${marked[@]}"
fast "marked push"
[[ "$reason" == "fast lane: feat/urgent-fix is marked, win takes its heavy jobs on pool-win-heavy-fast (heavy slots full, it takes the next free one)" ]] ||
  fail "marked push: reason '$reason'"
says "marked push" notice "pool-pick: auto picks win: fast lane: feat/urgent-fix is marked, win takes its heavy jobs on pool-win-heavy-fast"
grep -qF 'fast lane: feat/urgent-fix is marked' "$tmp/summary" || fail "marked push: not in the summary"
grep -q '^pool-pick detail: win state=accepting .* fast=pool-win-heavy-fast$' <<<"$out" || fail "marked push: no fast in the detail"$'\n'"$out"
diff <(cat "$tmp/urls") <(printf '%s\n' \
  https://api.github.com/repos/example-org/pool-status/actions/variables/POOL_STATUS_WIN \
  https://api.github.com/repos/example-org/pool-status/actions/variables/POOL_STATUS_UBUNTU \
  'https://api.github.com/repos/example-org/example-app/actions/runners?per_page=100&page=1' \
  'https://api.github.com/orgs/example-org/actions/runner-groups/42/runners?per_page=100&page=1' \
  https://api.github.com/repos/example-org/pool-status/actions/variables/POOL_FAST_LANE) ||
  fail "marked push: wrong requests"
grep -q sekrit "$tmp/args" && fail "marked push: the token reached curl's arguments"
unsaid "marked push" "今天要上線"
python3 -I - "$(grep '^::notice title=pool-pick::' <<<"$out" | sed 's/^::notice title=pool-pick:://')" <<'PY' || fail "the fast annotation does not match pool_report's PICK_RE"
import re, sys
m = re.search(r"pool-pick: (?P<mode>[A-Za-z0-9_-]+) picks (?P<runner>[a-z0-9]+): (?P<reason>.*)", sys.argv[1])
assert m and m["runner"] == "win" and m["reason"].startswith("fast lane: "), sys.argv[1]
PY
[[ "$(grep -c '' "$tmp/out")" == 7 ]] || fail "marked push: GITHUB_OUTPUT is not seven lines: $(cat "$tmp/out")"
# Without the mark for this run: the pick and its outputs of rules 6 and 7.
pick GITHUB_REF_NAME=main
plain "another branch" ubuntu
[[ "$reason" == "ubuntu has 2 free heavy slot(s)" ]] || fail "another branch: reason '$reason'"
lane "another branch" "the mark in force is for another repository or branch"
read_mark_once "another branch"
cp "$tmp/out" "$tmp/out.unmarked"
rm "$tmp/mark.body"
pick "${marked[@]}"
plain "no variable" ubuntu
lane "no variable" "no mark"
cmp -s "$tmp/out" "$tmp/out.unmarked" || fail "no variable: outputs differ from an unmarked branch's"
for patch in 'repo="other-app"' 'repo="Example-App"' 'branch="feat/urgent-fix2"' 'branch="feat/Urgent-fix"'; do
  mark fast-lane-valid.json "$patch"
  pick "${marked[@]}"
  plain "mark $patch" ubuntu
  lane "mark $patch" "the mark in force is for another repository or branch"
  cmp -s "$tmp/out" "$tmp/out.unmarked" || fail "mark $patch: outputs differ from an unmarked branch's"
done
mark fast-lane-valid.json
pick "${marked[@]}" GITHUB_REPOSITORY=other-org/example-app
plain "a repository of another owner than the status repo's" ubuntu
lane "another owner" "the mark in force is for another repository or branch"
# A pull request is its head branch; any other run its ref_name.
pick GITHUB_EVENT_NAME=pull_request POOL_PR_HEAD_REPO=example-org/example-app GITHUB_HEAD_REF=feat/urgent-fix GITHUB_REF_NAME=7/merge
fast "a pull request from the marked branch"
pick GITHUB_EVENT_NAME=pull_request POOL_PR_HEAD_REPO=example-org/example-app GITHUB_HEAD_REF=feat/other GITHUB_REF_NAME=feat/urgent-fix
plain "a pull request from another branch" ubuntu
pick GITHUB_EVENT_NAME=push GITHUB_HEAD_REF=feat/urgent-fix GITHUB_REF_NAME=main
plain "a push to main with a stray head_ref" ubuntu
pick GITHUB_EVENT_NAME=workflow_dispatch "${marked[@]}"
fast "workflow_dispatch on the marked branch"
mark fast-lane-valid.json 'branch="main"'
pick GITHUB_REF_NAME=main
fast "the mark rewritten to main after the merge"
mark fast-lane-valid.json 'branch="batch/20261218-0030"'
pick GITHUB_EVENT_NAME=pull_request POOL_PR_HEAD_REPO=example-org/example-app GITHUB_HEAD_REF=batch/20261218-0030
fast "a batch pull request"
# The branch reaches pick.py through the environment only: a hostile name is data.
mark fast-lane-valid.json
# shellcheck disable=SC2016 # the name must reach pick.py unexpanded
pick GITHUB_REF_NAME='$(touch pwned)`touch pwned`'
plain "a branch name with shell syntax" ubuntu
[[ ! -e "$tmp/pwned" && ! -e pwned ]] || fail "a branch name ran a command"
grep -n 'run:' "$here/action.yml" | grep -qF "\${{" && fail "action.yml puts an expression inside run:"
grep -qE 'head_ref|ref_name' "$here/action.yml" && fail "action.yml passes the branch through an expression"

# The format's own examples, read as poolcfg.read_mark reads them (reader rules:
# an unknown field is ignored).
for fixture in fast-lane-valid fast-lane-invalid-extra-field; do
  fast_reset
  mark "$fixture.json"
  pick "${marked[@]}"
  fast "$fixture"
done
for fixture in fast-lane-invalid-format:"unreadable: branch is missing or malformed" \
  fast-lane-invalid-no-words:"unreadable: said is missing or malformed" \
  fast-lane-invalid-order:"unreadable: until is not after since" \
  fast-lane-invalid-too-long:"unreadable: until is more than 24 hours after since"; do
  fast_reset
  mark "${fixture%%:*}.json"
  pick "${marked[@]}"
  plain "${fixture%%:*}" ubuntu
  lane "${fixture%%:*}" "${fixture#*:}"
  cmp -s "$tmp/out" "$tmp/out.unmarked" || fail "${fixture%%:*}: outputs differ from an unmarked branch's"
done
# The schema copy and pick.py agree on every field.
python3 -I - "$here/pick.py" "$fixtures/fast-lane-v1.schema.json" <<'PY' || fail "pick.py does not match fast-lane-v1.schema.json"
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("pick", sys.argv[1])
pick = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pick)
schema = json.load(open(sys.argv[2], encoding="utf-8"))
props = schema["properties"]
assert set(schema["required"]) == {"v", *pick.MARK_FIELDS}, schema["required"]
assert set(props) == set(schema["required"]) and props["v"] == {"const": 1}, props
for name, pattern in pick.MARK_FIELDS.items():
    assert props[name]["pattern"] == "^" + pattern.pattern + "$", (name, props[name])
    assert props[name]["type"] == "string"
assert props["said"]["maxLength"] == pick.MARK_SAID_MAX
assert set(props["said"]) == {"type", "pattern", "maxLength"}
assert all(set(props[n]) == {"type", "pattern"} for n in ("repo", "branch", "since", "until"))
PY
cases=$((cases + 1))

# More of the reading rules. Each value that is no mark keeps the ordinary pick.
x200="$(printf '%200s' '' | tr ' ' x)"
fast_reset
nomark=(
  'v=2' 'v=true' 'v="1"' 'v=DELETE' 'repo=DELETE' 'repo="-app"' 'repo="example_app"' 'branch="feat/urgent fix"'
  'branch=""' 'since="2026-12-18 10:00:00"' 'since="2026-13-45T25:00:00Z"' 'until=1766138400' 'said=""'
  'said="two\nlines"' 'said="cr\r"' 'said=null' "said=\"x$x200\""
  'until="2026-12-18T09:59:59Z"'
)
for patch in "${nomark[@]}"; do
  mark fast-lane-valid.json "$patch"
  pick "${marked[@]}"
  plain "mark $patch" ubuntu
  grep -q '^pool-pick fast lane: unreadable: .*: the ordinary label$' <<<"$out" || fail "mark $patch: not unreadable"$'\n'"$out"
done
for patch in 'v=1.0' 'unknown={"a":1}' "said=\"$x200\"" 'said="說了 200 字以內"'; do
  mark fast-lane-valid.json "$patch"
  pick "${marked[@]}"
  fast "a readable mark $patch"
done
for patch in 'repo="a"' "branch=\"${x200//x/b}\""; do
  mark fast-lane-valid.json "$patch"
  pick "${marked[@]}"
  plain "a readable mark $patch for another run" ubuntu
  lane "a readable mark $patch for another run" "the mark in force is for another repository or branch"
done
mark fast-lane-valid.json 'said="SAID-WORDS-NOT-FOR-LOGS"' 'extra="SAID-WORDS-NOT-FOR-LOGS"'
pick "${marked[@]}"
fast "said with unknown fields"
unsaid "said with unknown fields" SAID-WORDS-NOT-FOR-LOGS
mark fast-lane-valid.json "said=\"SAID-WORDS-NOT-FOR-LOGS$x200\""
pick "${marked[@]}"
plain "said too long" ubuntu
lane "said too long" "unreadable: said is longer than 200 characters"
unsaid "said too long" SAID-WORDS-NOT-FOR-LOGS
for value in 'not json' '[1]' '"text"' '' '{"v":1}'; do
  mark_value "$value"
  pick "${marked[@]}"
  plain "mark value '$value'" ubuntu
  grep -q '^pool-pick fast lane: unreadable: ' <<<"$out" || fail "mark value '$value': not unreadable"$'\n'"$out"
done
# A failed read is no mark and never fails the pick.
mark fast-lane-valid.json
for code in 403 500 fail; do
  http mark "$code"
  pick "${marked[@]}"
  plain "the mark read answers $code" ubuntu
done
lane "the mark read fails" "not read: request failed (curl exit 7)"
http mark 403
pick "${marked[@]}"
lane "the mark read answers 403" "not read: request failed (HTTP 403)"
printf '{"name":"POOL_FAST_LANE"}' > "$tmp/mark.body"
rm -f "$tmp/mark.status"
pick "${marked[@]}"
lane "a variable without a value" "not read: the variable has no value"
printf 'not json' > "$tmp/mark.body"
pick "${marked[@]}"
lane "a response that is not JSON" "not read: response is not json"

# In force from since (5 minutes of skew) until until, by the GitHub clock.
for when in "Fri, 18 Dec 2026 09:55:00 GMT:fast" "Fri, 18 Dec 2026 09:54:59 GMT:not begun: since 2026-12-18T10:00:00Z" \
  "Sat, 19 Dec 2026 09:59:59 GMT:fast" "Sat, 19 Dec 2026 10:00:00 GMT:ended: until 2026-12-19T10:00:00Z" \
  "Sun, 20 Dec 2026 10:00:00 GMT:ended: until 2026-12-19T10:00:00Z"; do
  fake_date="${when%% GMT:*} GMT"
  fast_reset
  pick "${marked[@]}"
  if [[ "${when#* GMT:}" == fast ]]; then fast "at $fake_date"; else
    plain "at $fake_date" ubuntu
    lane "at $fake_date" "${when#* GMT:}"
  fi
done
# Without a Date header the runner's clock decides, as for the status age.
iso() { python3 -I -c 'import datetime, sys; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), datetime.timezone.utc).strftime(sys.argv[2]))' "$1" "$2"; }
now_s="$(python3 -I -c 'import time; print(int(time.time()))')"
fake_date="$(iso "$now_s" '%a, %d %b %Y %H:%M:%S GMT')"
fast_reset
until_ok="$(iso $((now_s + 3600)) %Y-%m-%dT%H:%M:%SZ)"
mark fast-lane-valid.json "since=\"$(iso $((now_s - 3600)) %Y-%m-%dT%H:%M:%SZ)\"" "until=\"$until_ok\""
pick "${marked[@]}" FAKE_NO_DATE=1
want "no Date header, in force by the runner's clock" win
[[ "$heavy" == '"pool-win-heavy-fast"' ]] || fail "no Date header, in force: runs_on_heavy $heavy"
grep -qxF "pool-pick fast lane: marked until $until_ok: runs_on_heavy is pool-win-heavy-fast" <<<"$out" ||
  fail "no Date header, in force: no fast lane line"$'\n'"$out"
until_past="$(iso $((now_s - 60)) %Y-%m-%dT%H:%M:%SZ)"
mark fast-lane-valid.json "since=\"$(iso $((now_s - 3600)) %Y-%m-%dT%H:%M:%SZ)\"" "until=\"$until_past\""
pick "${marked[@]}" FAKE_NO_DATE=1
plain "no Date header, ended by the runner's clock" ubuntu
lane "no Date header, ended by the runner's clock" "ended: until $until_past"
fake_date="Fri, 18 Dec 2026 12:00:00 GMT"

# Only a fresh, accepting host that serves this run and has fast gets the label,
# and only then is the mark read.
fast_reset
var win status-valid-win-accepting.json 10
pick "${marked[@]}"
plain "no host has fast (before the install, after a rollback)" ubuntu
no_mark_read "no host has fast"
for patch in 'state="held"' 'state="paused"' 'state="draining"' 'repos=["pool-canary"]'; do
  var win status-valid-win-fast.json 10 "$patch"
  pick "${marked[@]}"
  plain "win with fast, $patch" ubuntu
  no_mark_read "win with fast, $patch"
done
var win status-valid-win-fast.json 121
pick "${marked[@]}"
plain "win with fast, offline" ubuntu
no_mark_read "win with fast, offline"
# Heavy slots 0 is an xl job borrowing them all (status.md "Admission"), not a
# host without heavy: the marked run still takes win's fast label, the next free
# one. Without a mark for this run the pick is the one without `fast`.
lent=('classes.heavy.slots=0' 'classes.heavy.busy=0' 'classes.heavy.queued=2' 'classes.xl.busy=1')
fast_reset
var win status-valid-win-fast.json 10 "${lent[@]}"
pick "${marked[@]}"
fast "win's heavy slots lent to xl"
[[ "$reason" == "fast lane: feat/urgent-fix is marked, win takes its heavy jobs on pool-win-heavy-fast (heavy slots full, it takes the next free one)" ]] ||
  fail "win's heavy slots lent to xl: reason '$reason'"
pick "${marked[@]}" POOL_MODE=win
fast "win's heavy slots lent to xl, pinned win"
pick "${marked[@]}" POOL_CLASSES=heavy
fast "win's heavy slots lent to xl, heavy only"
var ubuntu status-valid-ubuntu-accepting.json 10
pick "${marked[@]}"
fast "win's heavy slots lent to xl, a repository only win serves"
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]'
for run in "GITHUB_REF_NAME=main" "GITHUB_REF_NAME=main POOL_MODE=win" "GITHUB_REF_NAME=main ONLY_WIN=1"; do
  if [[ "$run" == *ONLY_WIN* ]]; then var ubuntu status-valid-ubuntu-accepting.json 10; fi
  var win status-valid-win-fast.json 10 "${lent[@]}" 'fast=DELETE'
  # shellcheck disable=SC2086 # the words of run are VAR=VALUE arguments
  pick $run
  cp "$tmp/out" "$tmp/out.nofast"
  var win status-valid-win-fast.json 10 "${lent[@]}"
  # shellcheck disable=SC2086
  pick $run
  cmp -s "$tmp/out" "$tmp/out.nofast" || fail "lent, unmarked ($run): outputs differ from a status without fast"$'\n'"$(cat "$tmp/out.nofast")"$'\n'"$(cat "$tmp/out")"
  cases=$((cases + 1))
done
[[ "$got" == win ]] || fail "lent, unmarked, only win serves: want win (the jobs wait), got $got"
# A host without a light slot still cannot take a run that asks for light.
fast_reset
var win status-valid-win-fast.json 10 'classes.light.slots=0' 'classes.light.busy=0'
pick "${marked[@]}"
plain "win with fast, no light slot" ubuntu
no_mark_read "win with fast, no light slot"
pick "${marked[@]}" POOL_CLASSES=heavy
fast "win with fast, no light slot, heavy only"
# A fast win cannot take the run: the ordinary choice, here a queue.
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2'
var win status-valid-win-fast.json 10 'state="paused"'
pick "${marked[@]}"
want "win paused, ubuntu full" ubuntu
# A fast field pick cannot use is no fast: the label is never given.
for patch in 'fast.label="pool-win-light-fast"' 'fast.label="pool-ubuntu-heavy-fast"' 'fast.label=7' 'fast.marked="yes"' \
  'fast.busy=-1' 'fast.queued=DELETE' 'fast=[]' 'fast=DELETE'; do
  fast_reset
  var win status-valid-win-fast.json 10 "$patch"
  pick "${marked[@]}"
  plain "win with $patch" ubuntu
  no_mark_read "win with $patch"
  grep -q 'fast=' <<<"$out" && fail "win with $patch: a fast label in the detail"$'\n'"$out"
done
fast_reset
var win status-invalid-fast-label.json 10
pick "${marked[@]}"
plain "status-invalid-fast-label" ubuntu
no_mark_read "status-invalid-fast-label"
pick "${marked[@]}" POOL_MODE=win
plain "status-invalid-fast-label, pinned win" win
var win status-valid-win-fast.json 10 'fast.marked=false' 'fast.busy=2' 'fast.queued=0'
pick "${marked[@]}"
fast "fast.marked false: the host has not read the mark yet"
fast_reset
pick GITHUB_REF_NAME=feat/urgent-fix POOL_MODE=win
fast "pinned win, marked"
# The fast lane goes before slowdown and fill; free slots are said.
fast_reset
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2'
pick "${marked[@]}"
fast "marked, every host full"
pick GITHUB_REF_NAME=main
want "unmarked, every host full" ubuntu
fast_reset
pick "${marked[@]}" POOL_SLOWDOWN=win=10 POOL_HEAVY_JOBS=9
fast "marked, slowdown would pick ubuntu"
pick "${marked[@]}" POOL_FILL=prefer
fast "marked, fill prefer ubuntu"
pick "${marked[@]}" POOL_MODE=pool
fast "marked, mode pool"
var win status-valid-win-fast.json 10 'classes.heavy.busy=1' 'classes.heavy.queued=0'
pick "${marked[@]}"
fast "marked, win has room"
[[ "$reason" == "fast lane: feat/urgent-fix is marked, win takes its heavy jobs on pool-win-heavy-fast (4 free heavy slot(s))" ]] ||
  fail "marked, win has room: reason '$reason'"
# Two hosts with fast: the one with the most free heavy slots.
fast_reset
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' \
  'fast={"label":"pool-ubuntu-heavy-fast","marked":true,"busy":0,"queued":0}'
pick "${marked[@]}"
want "two hosts with fast" ubuntu
[[ "$heavy" == '"pool-ubuntu-heavy-fast"' && "$light" == '"pool-ubuntu-light"' ]] || fail "two hosts with fast: $(cat "$tmp/out")"
# Modes and rules that come first are unchanged; a light-only workflow has no fast lane.
fast_reset
pick "${marked[@]}" POOL_MODE=ubuntu
plain "marked, pinned ubuntu" ubuntu
no_mark_read "marked, pinned ubuntu"
var win status-valid-win-fast.json 10 'state="held"'
pick "${marked[@]}" POOL_MODE=win
plain "marked, pinned win held: waits with the ordinary label" win
says "pinned win held, marked" warning "pinned to win, held: the jobs wait for it"
no_mark_read "marked, pinned win held"
fast_reset
pick "${marked[@]}" POOL_CLASSES=light
plain "marked, light only: a light tie to prefer ubuntu" ubuntu
no_mark_read "marked, light only"
pick "${marked[@]}" POOL_CLASSES=heavy
fast "marked, heavy only"
pick "${marked[@]}" POOL_MODE=github
removed "marked, mode github"
pick "${marked[@]}" GITHUB_ACTOR='dependabot[bot]'
refused "marked, Dependabot"
no_lookup "marked, Dependabot"
runners repo-runners 1 "self-hosted pool-win-heavy prod"
pick "${marked[@]}"
refused "marked, a production pool runner"
no_mark_read "marked, a production pool runner"
fast_reset
http var-ubuntu 401
pick "${marked[@]}"
refused "marked, ubuntu unreadable"
no_mark_read "marked, ubuntu unreadable"
fake_date="Wed, 18 Nov 2026 03:00:00 GMT"

### Rule 9: the light host. Heavy is picked as before; light stays on its host
# while that has a free light slot, else goes where one is free, else to a
# smaller light backlog.
# apart CASE HEAVY LIGHT: runner and runs_on_heavy are HEAVY's, runs_on_light LIGHT's.
apart() {
  want "$1" "$2"
  [[ "$heavy" == "\"pool-$2-heavy\"" && "$light" == "\"pool-$3-light\"" ]] || fail "$1: runs_on $(cat "$tmp/out")"
}
# The 02:26 numbers (2026-12-18, fill prefer win): win heavy 5 slots/1 free,
# light 1 slot/-5 free; ubuntu heavy 2 slots/2 free, light 2 slots/2 free.
at0226() {
  reset
  var win status-valid-win-accepting.json 10 'classes.heavy.slots=5' 'classes.heavy.busy=4' \
    'classes.light.busy=1' 'classes.light.queued=5' "$@"
  var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.light.busy=0'
}
w26=(POOL_FILL=prefer POOL_PREFER=win)
at0226
pick "${w26[@]}"
apart "02:26: heavy on win, light on ubuntu" win ubuntu
wantr "02:26 reason" win "win has 1 free heavy slot(s) (fill prefer); light on ubuntu: it has 2 free light slot(s), win none"
says "02:26" notice "pool-pick: auto picks win: win has 1 free heavy slot(s) (fill prefer); light on ubuntu: it has 2 free light slot(s), win none"
grep -qxF "    pool-pick: auto picks win: $reason" "$tmp/summary" || fail "02:26: not in the summary: $(cat "$tmp/summary")"
grep -q '^pool-pick detail: win .* heavy=5 slots/1 free light=1 slots/-5 free$' <<<"$out" || fail "02:26: win detail"$'\n'"$out"
grep -q '^pool-pick detail: ubuntu .* heavy=2 slots/2 free light=2 slots/2 free$' <<<"$out" || fail "02:26: ubuntu detail"$'\n'"$out"
[[ "$(grep -c '' "$tmp/out")" == 7 ]] || fail "02:26: GITHUB_OUTPUT is not seven lines: $(cat "$tmp/out")"
python3 -I - "$(grep '^::notice title=pool-pick::' <<<"$out" | sed 's/^::notice title=pool-pick:://')" <<'PY' || fail "the light annotation does not match pool_report's PICK_RE"
import re, sys
m = re.search(r"pool-pick: (?P<mode>[A-Za-z0-9_-]+) picks (?P<runner>[a-z0-9]+): (?P<reason>.*)", sys.argv[1])
assert m and m["runner"] == "win", sys.argv[1]
PY
pick "${w26[@]}" POOL_MODE=pool
apart "02:26, mode pool" win ubuntu
# win has a free light slot: both stay, and the reason has no light part.
at0226 'classes.light.busy=0' 'classes.light.queued=0'
pick "${w26[@]}"
plain "heavy's host has a free light slot" win
wantr "heavy's host has a free light slot: reason" win "win has 1 free heavy slot(s) (fill prefer)"
# Most free first; a tie goes to prefer, then to the hosts order.
at0226
var ubuntu2 status-valid-ubuntu-accepting.json 10 'host="ubuntu2"' 'repos=["example-app"]'
pick "${w26[@]}" POOL_HOSTS=win,ubuntu2,ubuntu
apart "ubuntu 2 free light, ubuntu2 1" win ubuntu
var ubuntu2 status-valid-ubuntu-accepting.json 10 'host="ubuntu2"' 'repos=["example-app"]' 'classes.light.busy=0'
pick "${w26[@]}" POOL_HOSTS=win,ubuntu2,ubuntu
apart "a light tie, prefer win is heavy's: the hosts order" win ubuntu2
pick POOL_HOSTS=win,ubuntu2,ubuntu POOL_SLOWDOWN=ubuntu=2.2,ubuntu2=2.2
apart "a light tie goes to prefer ubuntu" win ubuntu
rm -f "$tmp/var-ubuntu2.body"
# Only a fresh, accepting host that lists the repository and has light slots takes light.
for patch in 'state="held"' 'state="paused"' 'state="draining"' 'classes.light.slots=0'; do
  at0226
  var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.light.busy=0' "$patch"
  pick "${w26[@]}"
  plain "ubuntu $patch" win
  wantr "ubuntu $patch: reason" win "win has 1 free heavy slot(s) (fill prefer)"
done
at0226
var ubuntu status-valid-ubuntu-accepting.json 121 'repos=["example-app"]' 'classes.light.busy=0'
pick "${w26[@]}"
plain "ubuntu offline" win
var ubuntu status-valid-ubuntu-accepting.json 10 'classes.light.busy=0'
pick "${w26[@]}"
plain "ubuntu does not list the repository" win
# Heavy slots are not needed: an xl job borrowing them all leaves light free.
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.light.busy=0' \
  'classes.heavy.slots=0' 'classes.heavy.busy=0'
pick
apart "ubuntu's heavy slots lent to xl" win ubuntu
# Every light slot taken: the smallest backlog, a tie to heavy's host.
at0226
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.light.busy=2' 'classes.light.queued=1'
pick "${w26[@]}"
apart "light full: ubuntu 2 waiting, win 6" win ubuntu
wantr "light full: reason" win \
  "win has 1 free heavy slot(s) (fill prefer); light on ubuntu: light slots full, queued on ubuntu (2 job(s) waiting, this run included; 6 on win)"
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.light.busy=2' 'classes.light.queued=5'
pick "${w26[@]}"
plain "light full: a backlog tie stays on heavy's host" win
wantr "light full, tie: reason" win "win has 1 free heavy slot(s) (fill prefer)"
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.light.busy=2' 'classes.light.queued=9'
pick "${w26[@]}"
plain "light full: ubuntu's backlog is longer" win
# Two other hosts with a shorter light backlog than win: the shortest, a tie to
# prefer, then the hosts order.
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.light.busy=2' 'classes.light.queued=3'
var ubuntu2 status-valid-ubuntu-accepting.json 10 'host="ubuntu2"' 'repos=["example-app"]' 'classes.light.busy=2' 'classes.light.queued=1'
pick "${w26[@]}" POOL_HOSTS=win,ubuntu,ubuntu2
apart "light full: ubuntu2 2 waiting, ubuntu 4, win 6" win ubuntu2
wantr "light full, two shorter: reason" win \
  "win has 1 free heavy slot(s) (fill prefer); light on ubuntu2: light slots full, queued on ubuntu2 (2 job(s) waiting, this run included; 6 on win)"
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.light.busy=2' 'classes.light.queued=1'
pick "${w26[@]}" POOL_HOSTS=win,ubuntu2,ubuntu
apart "light full: a backlog tie of two shorter hosts, prefer win is heavy's: the hosts order" win ubuntu2
pick POOL_HOSTS=win,ubuntu2,ubuntu POOL_SLOWDOWN=ubuntu=2.2,ubuntu2=2.2
apart "light full: a backlog tie of two shorter hosts goes to prefer ubuntu" win ubuntu
rm -f "$tmp/var-ubuntu2.body"
# mode pool waits on a host that is not accepting (rule 7): a light slot there
# serves nobody, so light goes to an accepting host, even one without heavy slots.
reset
var win status-valid-win-paused.json 10 'classes.light.busy=0'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.slots=0' 'classes.heavy.busy=0'
pick POOL_MODE=pool POOL_PREFER=win
apart "mode pool waits on paused win, ubuntu accepting with light only" win ubuntu
cp "$tmp/out" "$tmp/out.pool"
pick POOL_MODE=auto POOL_PREFER=win
cmp -s "$tmp/out" "$tmp/out.pool" || fail "auto and pool differ with no candidate"$'\n'"$(cat "$tmp/out")"
pick POOL_MODE=pool POOL_PREFER=win
wantr "mode pool, paused win: reason" win \
  "no pool host is accepting (win: paused; ubuntu: no heavy slot): waits on win; light on ubuntu: it has 1 free light slot(s), win is paused"
var win status-valid-win-accepting.json 500 'classes.light.busy=0'
pick POOL_MODE=pool POOL_PREFER=win
apart "mode pool waits on stale win, ubuntu accepting with light only" win ubuntu
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.slots=0' 'classes.heavy.busy=0' \
  'classes.light.busy=2' 'classes.light.queued=4'
pick POOL_MODE=pool POOL_PREFER=win
apart "mode pool, stale win, ubuntu's light slots full: still ubuntu" win ubuntu
wantr "mode pool, stale win, ubuntu full: reason" win \
  "no pool host is accepting (win: offline (status 500s old); ubuntu: no heavy slot): waits on win; light on ubuntu: light slots full, queued on ubuntu (5 job(s) waiting, this run included; win is offline (status 500s old))"
var ubuntu status-valid-ubuntu-accepting.json 500 'repos=["example-app"]' 'classes.heavy.slots=0' 'classes.heavy.busy=0'
pick POOL_MODE=pool POOL_PREFER=win
plain "mode pool, both stale: light waits with heavy" win
# The fast lane: heavy on the fast label, light by this rule.
fake_date="Fri, 18 Dec 2026 12:00:00 GMT"
fast_reset
var win status-valid-win-fast.json 10 'classes.light.busy=1' 'classes.light.queued=1'
pick "${marked[@]}"
want "fast lane, win light full" win
[[ "$heavy" == '"pool-win-heavy-fast"' && "$light" == '"pool-ubuntu-light"' ]] || fail "fast lane, win light full: $(cat "$tmp/out")"
[[ "$reason" == "fast lane: feat/urgent-fix is marked, win takes its heavy jobs on pool-win-heavy-fast (heavy slots full, it takes the next free one); light on ubuntu: it has 1 free light slot(s), win none" ]] ||
  fail "fast lane, win light full: reason '$reason'"
grep -qxF 'pool-pick fast lane: marked until 2026-12-19T10:00:00Z: runs_on_heavy is pool-win-heavy-fast' <<<"$out" ||
  fail "fast lane, win light full: no fast lane line"$'\n'"$out"
pick "${marked[@]}" POOL_MODE=win
fast "fast lane, win light full, pinned win: light stays"
fake_date="Wed, 18 Nov 2026 03:00:00 GMT"
# light-jobs n: light stays while heavy's host has n free light slots; with
# fewer but some free there it moves only to a host with more free light slots.
# The 2026-12-18 numbers (two light jobs): win heavy
# 5 slots/3 free, light 1 slot/1 free; ubuntu heavy 2 slots/2 free, light 2
# slots/2 free (at1218 busy=0) or 2 slots/1 free (at1218 busy=1).
at1218() {
  reset
  var win status-valid-win-accepting.json 11 'classes.heavy.slots=5' 'classes.heavy.busy=2'
  var ubuntu status-valid-ubuntu-accepting.json 28 'repos=["example-app"]' "classes.light.busy=$1"
}
at1218 0
pick POOL_LIGHT_JOBS=2
apart "12-18, light-jobs 2, ubuntu 2 free: light on ubuntu" win ubuntu
wantr "12-18, light-jobs 2, ubuntu 2 free: reason" win \
  "win has 3 free heavy slot(s); light on ubuntu: it has 2 free light slot(s), 1 on win for 2 light jobs"
says "12-18, light-jobs 2" notice "pool-pick: auto picks win: win has 3 free heavy slot(s); light on ubuntu: it has 2 free light slot(s), 1 on win for 2 light jobs"
grep -q '^pool-pick detail: win state=accepting age=11s .* heavy=5 slots/3 free light=1 slots/1 free$' <<<"$out" || fail "12-18: win detail"$'\n'"$out"
grep -q '^pool-pick detail: ubuntu state=accepting age=28s .* heavy=2 slots/2 free light=2 slots/2 free$' <<<"$out" || fail "12-18: ubuntu detail"$'\n'"$out"
for n in '' 1; do
  pick POOL_LIGHT_JOBS="$n"
  plain "12-18, light-jobs '$n', ubuntu 2 free: light stays" win
  wantr "12-18, light-jobs '$n', ubuntu 2 free: reason" win "win has 3 free heavy slot(s)"
done
at1218 1
for n in '' 1 2; do
  pick POOL_LIGHT_JOBS="$n"
  plain "12-18, light-jobs '$n', 1 free on both: light stays" win
  wantr "12-18, light-jobs '$n', 1 free on both: reason" win "win has 3 free heavy slot(s)"
done
# More free than heavy's host is not enough for n: the most free still goes.
at1218 0
pick POOL_LIGHT_JOBS=3
apart "light-jobs 3, win 1 free, ubuntu 2" win ubuntu
wantr "light-jobs 3: reason" win \
  "win has 3 free heavy slot(s); light on ubuntu: it has 2 free light slot(s), 1 on win for 3 light jobs"
# heavy's host has n free: light stays, even when another host has more.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=5' 'classes.heavy.busy=2' 'classes.light.slots=2'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.light.slots=4' 'classes.light.busy=0'
pick POOL_LIGHT_JOBS=2
plain "light-jobs 2, win 2 free, ubuntu 4: light stays" win
wantr "light-jobs 2, win 2 free: reason" win "win has 3 free heavy slot(s)"
pick POOL_LIGHT_JOBS=3
apart "light-jobs 3, win 2 free, ubuntu 4: light on ubuntu" win ubuntu
wantr "light-jobs 3, win 2 free, ubuntu 4: reason" win \
  "win has 3 free heavy slot(s); light on ubuntu: it has 4 free light slot(s), 2 on win for 3 light jobs"
# The most free first; a tie goes to prefer, then the hosts order.
at1218 0
var ubuntu2 status-valid-ubuntu-accepting.json 10 'host="ubuntu2"' 'repos=["example-app"]' 'classes.light.slots=3' 'classes.light.busy=0'
pick POOL_LIGHT_JOBS=2 POOL_HOSTS=win,ubuntu,ubuntu2
apart "light-jobs 2: ubuntu2 3 free beats ubuntu 2" win ubuntu2
var ubuntu2 status-valid-ubuntu-accepting.json 10 'host="ubuntu2"' 'repos=["example-app"]' 'classes.light.busy=0'
pick POOL_LIGHT_JOBS=2 POOL_HOSTS=win,ubuntu2,ubuntu
apart "light-jobs 2: a tie goes to prefer ubuntu" win ubuntu
pick POOL_LIGHT_JOBS=2 POOL_HOSTS=win,ubuntu2,ubuntu POOL_PREFER=win
apart "light-jobs 2: a tie, prefer win is heavy's: the hosts order" win ubuntu2
rm -f "$tmp/var-ubuntu2.body"
# Only a host rule 9 may use takes light.
for patch in 'state="held"' 'state="draining"' 'repos=["pool-canary"]'; do
  at1218 0
  var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.light.busy=0' "$patch"
  pick POOL_LIGHT_JOBS=2
  plain "light-jobs 2, ubuntu $patch: light stays" win
done
at1218 0
var ubuntu status-valid-ubuntu-accepting.json 121 'repos=["example-app"]' 'classes.light.busy=0'
pick POOL_LIGHT_JOBS=2
plain "light-jobs 2, ubuntu offline: light stays" win
# 0 free on heavy's host: what light-jobs 1 gives.
for n in 1 2 5; do
  at0226
  pick "${w26[@]}" POOL_LIGHT_JOBS=$n
  apart "02:26, light-jobs $n" win ubuntu
  wantr "02:26, light-jobs $n: reason" win "win has 1 free heavy slot(s) (fill prefer); light on ubuntu: it has 2 free light slot(s), win none"
  var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.light.busy=2' 'classes.light.queued=1'
  pick "${w26[@]}" POOL_LIGHT_JOBS=$n
  apart "02:26 light full, light-jobs $n" win ubuntu
  wantr "02:26 light full, light-jobs $n: reason" win \
    "win has 1 free heavy slot(s) (fill prefer); light on ubuntu: light slots full, queued on ubuntu (2 job(s) waiting, this run included; 6 on win)"
done
# Exactly 0 free on heavy's host (busy 1, queued 0) with light-jobs 2: the
# none-free path, as light-jobs 1 gives.
at1218 0
var win status-valid-win-accepting.json 11 'classes.heavy.slots=5' 'classes.heavy.busy=2' 'classes.light.busy=1'
for n in 1 2; do
  pick POOL_LIGHT_JOBS=$n
  apart "win light 0 free, light-jobs $n" win ubuntu
  wantr "win light 0 free, light-jobs $n: reason" win \
    "win has 3 free heavy slot(s); light on ubuntu: it has 2 free light slot(s), win none"
done
var ubuntu status-valid-ubuntu-accepting.json 28 'repos=["example-app"]' 'classes.light.busy=2'
pick POOL_LIGHT_JOBS=2
plain "win light 0 free, ubuntu 0 free, light-jobs 2: a backlog tie stays" win
wantr "win light 0 free, ubuntu 0 free, light-jobs 2: reason" win "win has 3 free heavy slot(s)"
# A host id keeps light with heavy; one class ignores light-jobs.
at1218 0
pick POOL_LIGHT_JOBS=2 POOL_MODE=win
plain "light-jobs 2, pinned win" win
pick POOL_LIGHT_JOBS=2 POOL_CLASSES=heavy
plain "light-jobs 2, heavy only" win
# A malformed light-jobs fails before anything is read.
for bad in 0 -1 x 1.5 01 1234567 ' 2x' ２; do
  pick POOL_LIGHT_JOBS="$bad"
  cases=$((cases + 1))
  [[ "$code" == 1 && -z "$got" ]] || fail "light-jobs '$bad' was accepted: exit $code, runner '$got'"
  grep -qF '::error title=pool-pick::light-jobs must be empty or a positive integer' <<<"$out" ||
    fail "light-jobs '$bad': no light-jobs error"$'\n'"$out"
  no_lookup "light-jobs '$bad'"
done
# Unchanged: a host id, untrusted, production, unreadable, one class.
at0226
pick "${w26[@]}" POOL_MODE=win
plain "02:26, pinned win" win
wantr "02:26, pinned win: reason" win "pinned to win (1 free heavy slot(s))"
at0226
pick "${w26[@]}" GITHUB_ACTOR='dependabot[bot]'
refused "02:26, Dependabot"
runners repo-runners 1 "self-hosted pool-ubuntu-light prod"
pick "${w26[@]}"
refused "02:26, a production pool runner"
at0226
http var-ubuntu 401
pick "${w26[@]}"
refused "02:26, ubuntu unreadable"
at0226
pick "${w26[@]}" POOL_CLASSES=heavy
plain "02:26, heavy only" win
wantr "02:26, heavy only: reason" win "win has 1 free heavy slot(s) (fill prefer)"
pick "${w26[@]}" POOL_CLASSES=light
plain "02:26, light only: rule 6 on light" ubuntu
wantr "02:26, light only: reason" ubuntu "ubuntu has 2 free light slot(s)"

### split-heavy: greedy expected-finish per-job split across accepting hosts.
# want_split CASE RUNNER HEAVY_JOBS_JSON HEAVY_RUNNERS_JSON SLOWDOWN REASON
want_split() {
  wantr "$1" "$2" "$6"
  [[ "$heavy_jobs_out" == "$3" ]] || fail "$1: runs_on_heavy_jobs '$heavy_jobs_out', want '$3'"
  [[ "$heavy_runners" == "$4" ]] || fail "$1: heavy_runners '$heavy_runners', want '$4'"
  [[ "$heavy_slowdown" == "$5" ]] || fail "$1: heavy_slowdown '$heavy_slowdown', want '$5'"
}

# Malformed split-heavy (including whitespace-only and padded values) fails before any lookup.
for bad in True False yes no 1 0 all 'true ' ' true' 'false ' ' ' '  ' $'\t' $'true\n'; do
  pick POOL_SPLIT_HEAVY="$bad"
  cases=$((cases + 1))
  [[ "$code" == 1 && -z "$got" ]] || fail "split-heavy '$bad' was accepted: exit $code, runner '$got'"
  grep -qF '::error title=pool-pick::split-heavy must be empty, true or false' <<<"$out" ||
    fail "split-heavy '$bad': no error"$'\n'"$out"
  no_lookup "split-heavy '$bad'"
done

# 10-job split with slowdown: win 5 slots (5 busy, 8 queued -> a=13),
# ubuntu 2 slots (1 busy -> a=1), ubuntu=2.2 -> 7 win (finish 4.0), 3 ubuntu (finish 4.4).
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=5' 'classes.heavy.busy=5' 'classes.heavy.queued=8'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=1'
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win
want_split "split 10 heavy: 7 win, 3 ubuntu" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["win","win","win","win","win","win","win","ubuntu","ubuntu","ubuntu"]' \
  "1.0" \
  "split 10 heavy: 7 win (finish 4.0), 3 ubuntu (finish 4.4) (slowdown)"
[[ "$heavy" == '"pool-win-heavy"' && "$light" == '"pool-win-light"' ]] || fail "split 10 heavy: runs_on $(cat "$tmp/out")"
says "split 10 heavy" notice "pool-pick: auto picks win: split 10 heavy: 7 win (finish 4.0), 3 ubuntu (finish 4.4) (slowdown)"
grep -qxF "    pool-pick: auto picks win: $reason" "$tmp/summary" || fail "split 10 heavy: summary $(cat "$tmp/summary")"
python3 -I - "$(grep '^::notice title=pool-pick::' <<<"$out" | sed 's/^::notice title=pool-pick:://')" <<'PY' || fail "split annotation does not match PICK_RE"
import re, sys
m = re.search(r"pool-pick: (?P<mode>[A-Za-z0-9_-]+) picks (?P<runner>[a-z0-9]+): (?P<reason>.*)", sys.argv[1])
assert m and m["mode"] == "auto" and m["runner"] == "win" and m["reason"].startswith("split 10 heavy:"), sys.argv[1]
PY
# Same state with mode=pool splits identically.
pick POOL_MODE=pool POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win
want_split "split 10 heavy, mode pool" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["win","win","win","win","win","win","win","ubuntu","ubuntu","ubuntu"]' \
  "1.0" \
  "split 10 heavy: 7 win (finish 4.0), 3 ubuntu (finish 4.4) (slowdown)"

# Exact decimal tie during greedy split (11 * 1.0 == 5 * 2.2) goes to prefer.
# win: 2 slots, 2 busy + 18 queued (a=20 -> k=1 finish 11.0);
# ubuntu: 2 slots, 2 busy + 6 queued (a=8 -> k=1 finish 11.0).
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=18'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=6'
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=3 POOL_PREFER=win
want_split "split tie to prefer win (2 win, 1 ubuntu)" win \
  '["pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy"]' \
  '["win","win","ubuntu"]' \
  "1.0" \
  "split 3 heavy: 2 win (finish 11.0), 1 ubuntu (finish 11.0) (slowdown)"
# Flip prefer to ubuntu: ubuntu gets 2, win gets 1. Output array is STILL sorted fastest first (win then ubuntu),
# while runner is ubuntu (most jobs: 2 > 1), heavy_slowdown is 2.2, and runs_on_heavy is runs_on_heavy_jobs[0] (win).
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=3 POOL_PREFER=ubuntu
want_split "split tie to prefer ubuntu (1 win, 2 ubuntu; sorted fastest first)" ubuntu \
  '["pool-win-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["win","ubuntu","ubuntu"]' \
  "2.2" \
  "split 3 heavy: 1 win (finish 11.0), 2 ubuntu (finish 11.0) (slowdown)"
[[ "$heavy" == '"pool-win-heavy"' ]] || fail "split fastest first: runs_on_heavy $heavy"
# Equal job counts (1 win, 1 ubuntu): runner tie goes to prefer.
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=4'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=0'
# win a=6 (k=1: ceil(7/2)=4.0), ubuntu a=0 (k=1: 2.2 -> ubuntu, a=1; k=2: ceil(2/2)*2.2=2.2 -> ubuntu, a=2;
# wait: with ubuntu busy=1, k=1 -> ubuntu (2.2, a=2), k=2 -> win (4.0 vs 4.4) => 1 win, 1 ubuntu!).
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=1'
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=2 POOL_PREFER=win
want_split "split equal count tie: runner is prefer win" win \
  '["pool-win-heavy","pool-ubuntu-heavy"]' \
  '["win","ubuntu"]' \
  "1.0" \
  "split 2 heavy: 1 win (finish 4.0), 1 ubuntu (finish 2.2) (slowdown)"
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=2 POOL_PREFER=ubuntu
want_split "split equal count tie: runner is prefer ubuntu, array still win first" ubuntu \
  '["pool-win-heavy","pool-ubuntu-heavy"]' \
  '["win","ubuntu"]' \
  "2.2" \
  "split 2 heavy: 1 win (finish 4.0), 1 ubuntu (finish 2.2) (slowdown)"
[[ "$heavy" == '"pool-win-heavy"' ]] || fail "split equal count tie: runs_on_heavy $heavy"

# Three hosts sorted fastest first by slowdown factor (win 1.0, ubuntu2 1.5, ubuntu 2.2).
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=4'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=1'
var ubuntu2 status-valid-ubuntu-accepting.json 10 'host="ubuntu2"' 'repos=["example-app"]' 'classes.heavy.busy=1'
# k=1: win 4.0, ubuntu2 1.5, ubuntu 2.2 -> ubuntu2 (a=2, c=1)
# k=2: win 4.0, ubuntu2 3.0, ubuntu 2.2 -> ubuntu (a=2, c=1)
# k=3: win 4.0, ubuntu2 3.0, ubuntu 4.4 -> ubuntu2 (a=3, c=2)
# k=4: win 4.0, ubuntu2 3.0, ubuntu 4.4 -> ubuntu2 (a=4, c=3)
# k=5: win 4.0, ubuntu2 4.5, ubuntu 4.4 -> win (a=7, c=1)
pick POOL_HOSTS=win,ubuntu,ubuntu2 POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2,ubuntu2=1.5 POOL_HEAVY_JOBS=5 POOL_PREFER=win
want_split "split three hosts sorted fastest first" ubuntu2 \
  '["pool-win-heavy","pool-ubuntu2-heavy","pool-ubuntu2-heavy","pool-ubuntu2-heavy","pool-ubuntu-heavy"]' \
  '["win","ubuntu2","ubuntu2","ubuntu2","ubuntu"]' \
  "1.5" \
  "split 5 heavy: 1 win (finish 4.0), 3 ubuntu2 (finish 3.0), 1 ubuntu (finish 2.2) (slowdown)"
rm -f "$tmp/var-ubuntu2.body"

# All jobs land on one host under split-heavy: aligns with single-host reason.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=5' 'classes.heavy.busy=0'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=0'
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win
want_split "split all on win (slowdown)" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy"]' \
  '["win","win","win","win","win","win","win","win","win","win"]' \
  "1.0" \
  "win finish 2.0 < ubuntu 11.0 (slowdown)"
# Without slowdown, all jobs land on one host with room and when pool full (+ max-backlog).
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2'
pick POOL_SPLIT_HEAVY=true POOL_HEAVY_JOBS=3 POOL_PREFER=win
want_split "split all on win (no slowdown, room)" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy"]' \
  '["win","win","win"]' \
  "1.0" \
  "win has 5 free heavy slot(s)"
var win status-valid-win-accepting.json 10 'classes.heavy.slots=5' 'classes.heavy.busy=5'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=5'
pick POOL_SPLIT_HEAVY=true POOL_HEAVY_JOBS=3 POOL_PREFER=win
want_split "split all on win (no slowdown, pool full)" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy"]' \
  '["win","win","win"]' \
  "1.0" \
  "pool full, queued on win (3 job(s) waiting, this run included)"

# Split without slowdown: fill=prefer fills prefer's free slots first, then greedy finish.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=5' 'classes.heavy.busy=4'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=0'
pick POOL_SPLIT_HEAVY=true POOL_FILL=prefer POOL_PREFER=win POOL_HEAVY_JOBS=4
want_split "split without slowdown, fill prefer" win \
  '["pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["win","win","ubuntu","ubuntu"]' \
  "1.0" \
  "split 4 heavy: 2 win (finish 2.0), 2 ubuntu (finish 1.0) (fill prefer)"
# Split without slowdown, fill=spread (default): tie goes to prefer (ubuntu), then win.
# k=1..2: ubuntu (finish 1 vs 1 -> prefer ubuntu, a=2), k=3: win (1 vs 2, a=5), k=4: ubuntu (2 vs 2 -> prefer ubuntu, a=3).
pick POOL_SPLIT_HEAVY=true POOL_HEAVY_JOBS=4
want_split "split without slowdown, fill spread" ubuntu \
  '["pool-ubuntu-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy","pool-win-heavy"]' \
  '["ubuntu","ubuntu","ubuntu","win"]' \
  "1.0" \
  "split 4 heavy: 3 ubuntu (finish 2.0), 1 win (finish 1.0)"

# heavy-jobs=1 with split-heavy=true is equivalent to split-heavy=false.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=4' 'classes.heavy.busy=3'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=0'
pick POOL_PREFER=win POOL_HEAVY_JOBS=1
cp "$tmp/out" "$tmp/out.nosplit1"
pick POOL_SPLIT_HEAVY=true POOL_PREFER=win POOL_HEAVY_JOBS=1
cmp -s "$tmp/out" "$tmp/out.nosplit1" || fail "heavy-jobs=1: split-heavy=true differs from false"$'\n'"$(cat "$tmp/out.nosplit1")"$'\n'"$(cat "$tmp/out")"
cases=$((cases + 1))

# A full pool under split-heavy: the split queues, however long the backlog.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=5' 'classes.heavy.busy=5' 'classes.heavy.queued=8'
# Both hosts are full: win free=-8 (a=13), ubuntu free=0 (a=2) -> split is 8 win (waiting=16), 2 ubuntu (waiting=2).
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2'
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win
want_split "split full, 16 waiting on win" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["win","win","win","win","win","win","win","win","ubuntu","ubuntu"]' \
  "1.0" \
  "split 10 heavy: 8 win (finish 5.0), 2 ubuntu (finish 4.4) (slowdown)"
# win (slots=2, busy=2, queued=0 -> free=0, a=2), ubuntu (slots=5, busy=5, queued=3 -> free=-3, a=8),
# 3 jobs, prefer win, no slowdown -> [win, win, ubuntu] (win waiting=2, ubuntu waiting=4).
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=0'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.slots=5' 'classes.heavy.busy=5' 'classes.heavy.queued=3'
pick POOL_SPLIT_HEAVY=true POOL_HEAVY_JOBS=3 POOL_PREFER=win
want_split "split full, no slowdown: [win,win,ubuntu]" win \
  '["pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy"]' \
  '["win","win","ubuntu"]' \
  "1.0" \
  "split 3 heavy: 2 win (finish 2.0), 1 ubuntu (finish 2.0)"

# Fast lane takes precedence over split-heavy: all N jobs get the fast label.
fake_date="Fri, 18 Dec 2026 12:00:00 GMT"
fast_reset
pick "${marked[@]}" POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=4 POOL_PREFER=win
want_split "split-heavy: fast lane gives all 4 jobs the fast label" win \
  '["pool-win-heavy-fast","pool-win-heavy-fast","pool-win-heavy-fast","pool-win-heavy-fast"]' \
  '["win","win","win","win"]' \
  "1.0" \
  "fast lane: feat/urgent-fix is marked, win takes its heavy jobs on pool-win-heavy-fast (heavy slots full, it takes the next free one)"
[[ "$heavy" == '"pool-win-heavy-fast"' && "$light" == '"pool-win-light"' ]] || fail "split fast lane: $(cat "$tmp/out")"
# Unmarked branch with same status splits across win and ubuntu (win has 5 slots, 5 busy, 3 queued -> a=8; ubuntu 2 slots, 0 busy -> a=0).
# k=1: win ceil(9/5)=2.0, ubuntu 2.2 -> win (a=9, c=1)
# k=2: win ceil(10/5)=2.0, ubuntu 2.2 -> win (a=10, c=2)
# k=3: win ceil(11/5)=3.0, ubuntu 2.2 -> ubuntu (a=1, c=1)
# k=4: win 3.0, ubuntu ceil(2/2)*2.2=2.2 -> ubuntu (a=2, c=2)
pick GITHUB_REF_NAME=main POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=4 POOL_PREFER=win
want_split "split-heavy: unmarked branch splits normally" win \
  '["pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["win","win","ubuntu","ubuntu"]' \
  "1.0" \
  "split 4 heavy: 2 win (finish 2.0), 2 ubuntu (finish 2.2) (slowdown)"
# xl borrowing all heavy slots on win: marked branch still takes fast lane for all N jobs.
var win status-valid-win-fast.json 10 "${lent[@]}"
pick "${marked[@]}" POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=3 POOL_PREFER=win
want_split "split-heavy: xl lent all win slots + fast lane" win \
  '["pool-win-heavy-fast","pool-win-heavy-fast","pool-win-heavy-fast"]' \
  '["win","win","win"]' \
  "1.0" \
  "fast lane: feat/urgent-fix is marked, win takes its heavy jobs on pool-win-heavy-fast (heavy slots full, it takes the next free one)"
# xl borrowing all heavy slots on win, unmarked: win excluded by rule 5, all jobs go to ubuntu.
pick GITHUB_REF_NAME=main POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=3 POOL_PREFER=win
want_split "split-heavy: xl lent all win slots, unmarked goes to ubuntu" ubuntu \
  '["pool-ubuntu-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["ubuntu","ubuntu","ubuntu"]' \
  "2.2" \
  "ubuntu finish 4.4 (slowdown)"
fake_date="Wed, 18 Nov 2026 03:00:00 GMT"

# xl reduces win heavy slots to 1 (1 busy): jobs overflow to ubuntu quickly.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=1' 'classes.heavy.busy=1'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=0'
# k=1: win ceil(2/1)=2.0, ubuntu 2.2 -> win (a=2, c=1)
# k=2: win ceil(3/1)=3.0, ubuntu 2.2 -> ubuntu (a=1, c=1)
# k=3: win 3.0, ubuntu 2.2 -> ubuntu (a=2, c=2)
# k=4: win 3.0, ubuntu 4.4 -> win (a=3, c=2)
# k=5: win 4.0, ubuntu 4.4 -> win (a=4, c=3)
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=5 POOL_PREFER=win
want_split "split-heavy: xl leaves win with 1 slot" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["win","win","win","ubuntu","ubuntu"]' \
  "1.0" \
  "split 5 heavy: 3 win (finish 4.0), 2 ubuntu (finish 2.2) (slowdown)"

# Guard/paused host excluded; fixed modes, light-only and rule 9 interact cleanly.
reset
var win status-valid-win-paused.json 10 'classes.heavy.slots=5' 'classes.heavy.busy=0'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=0'
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=3 POOL_PREFER=win
want_split "split-heavy: paused win excluded, all go to ubuntu" ubuntu \
  '["pool-ubuntu-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["ubuntu","ubuntu","ubuntu"]' \
  "2.2" \
  "ubuntu finish 4.4 (slowdown)"
reset
pick POOL_MODE=win POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=3
want_split "split-heavy: fixed mode win does not split" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy"]' \
  '["win","win","win"]' \
  "1.0" \
  "pinned to win (0 free heavy slot(s))"
pick POOL_MODE=ubuntu POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=2
want_split "split-heavy: fixed mode ubuntu does not split" ubuntu \
  '["pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["ubuntu","ubuntu"]' \
  "2.2" \
  "pinned to ubuntu (2 free heavy slot(s))"
pick POOL_CLASSES=light POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=3
want "split-heavy: light-only workflow does not split" win
# Rule 9 still moves light off runner when heavy is split.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=5' 'classes.heavy.busy=5' 'classes.heavy.queued=8' \
  'classes.light.busy=1' 'classes.light.queued=2'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=1' 'classes.light.busy=0'
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win
want_split "split-heavy with rule 9 light move" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["win","win","win","win","win","win","win","ubuntu","ubuntu","ubuntu"]' \
  "1.0" \
  "split 10 heavy: 7 win (finish 4.0), 3 ubuntu (finish 4.4) (slowdown); light on ubuntu: it has 2 free light slot(s), win none"
[[ "$light" == '"pool-ubuntu-light"' ]] || fail "split-heavy with rule 9: runs_on_light $light"

# Empty/absent split-heavy and split-heavy=false produce byte-identical v0.17.0 outputs
# (runner, runs_on_heavy, runs_on_light, reason) and identical full GITHUB_OUTPUT.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=5' 'classes.heavy.busy=5' 'classes.heavy.queued=8'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=1'
pick POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win
cp "$tmp/out" "$tmp/out.absent"
printf '%s\n' "$out" > "$tmp/stdout.absent"
head -n 4 "$tmp/out.absent" > "$tmp/v017.absent"
pick POOL_SPLIT_HEAVY= POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win
cmp -s "$tmp/out" "$tmp/out.absent" || fail "split-heavy empty differs from absent"
pick POOL_SPLIT_HEAVY=false POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win
cmp -s "$tmp/out" "$tmp/out.absent" || fail "split-heavy=false differs from absent"
diff -u "$tmp/stdout.absent" <(printf '%s\n' "$out") || fail "split-heavy=false stdout differs from absent"
diff -u "$tmp/v017.absent" <(printf '%s\n' \
  'runner=win' \
  'runs_on_heavy="pool-win-heavy"' \
  'runs_on_light="pool-win-light"' \
  'reason=win finish 5.0 < ubuntu 13.2 (slowdown)') || fail "split-heavy absent v0.17.0 outputs mismatch"
[[ "$heavy_jobs_out" == '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy"]' ]] ||
  fail "split-heavy absent runs_on_heavy_jobs: $heavy_jobs_out"
[[ "$heavy_runners" == '["win","win","win","win","win","win","win","win","win","win"]' ]] ||
  fail "split-heavy absent heavy_runners: $heavy_runners"
[[ "$heavy_slowdown" == "1.0" ]] || fail "split-heavy absent heavy_slowdown: $heavy_slowdown"
cases=$((cases + 3))

### bounded overflow: max-overflow-per-run and max-overflow-ahead (split-heavy and whole-run).
# Malformed values (negative, float, non-integer, leading zero, >6 digits, padded, whitespace, fullwidth) fail before any lookup.
# 0 is valid (non-negative integer); empty is unlimited.
for bad in -1 -5 -0 1.5 two 00 01 1234567 '2 ' ' 2' ' ' $'\t' $'2\n' ２; do
  pick POOL_MAX_OVERFLOW_PER_RUN="$bad"
  cases=$((cases + 1))
  [[ "$code" == 1 && -z "$got" ]] || fail "max-overflow-per-run '$bad' was accepted: exit $code, runner '$got'"
  grep -qF '::error title=pool-pick::max-overflow-per-run must be empty or a non-negative integer' <<<"$out" ||
    fail "max-overflow-per-run '$bad': no error"$'\n'"$out"
  no_lookup "max-overflow-per-run '$bad'"

  pick POOL_MAX_OVERFLOW_AHEAD="$bad"
  cases=$((cases + 1))
  [[ "$code" == 1 && -z "$got" ]] || fail "max-overflow-ahead '$bad' was accepted: exit $code, runner '$got'"
  grep -qF '::error title=pool-pick::max-overflow-ahead must be empty or a non-negative integer' <<<"$out" ||
    fail "max-overflow-ahead '$bad': no error"$'\n'"$out"
  no_lookup "max-overflow-ahead '$bad'"
done

# Unset and empty overflow caps under split-heavy=true match pinned v0.18.0 outputs byte-for-byte.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=5' 'classes.heavy.busy=5' 'classes.heavy.queued=8'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=1'
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win
cp "$tmp/out" "$tmp/out.uncapped"
cp "$tmp/summary" "$tmp/summary.uncapped"
printf '%s\n' "$out" > "$tmp/stdout.uncapped"
diff -u "$tmp/out.uncapped" <(printf '%s\n' \
  'runner=win' \
  'runs_on_heavy="pool-win-heavy"' \
  'runs_on_light="pool-win-light"' \
  'reason=split 10 heavy: 7 win (finish 4.0), 3 ubuntu (finish 4.4) (slowdown)' \
  'runs_on_heavy_jobs=["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  'heavy_runners=["win","win","win","win","win","win","win","ubuntu","ubuntu","ubuntu"]' \
  'heavy_slowdown=1.0') || fail "unset overflow caps diverged from pinned v0.18.0 GITHUB_OUTPUT"
says "unset overflow caps v0.18.0 notice" notice \
  "pool-pick: auto picks win: split 10 heavy: 7 win (finish 4.0), 3 ubuntu (finish 4.4) (slowdown)"
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win \
  POOL_MAX_OVERFLOW_PER_RUN= POOL_MAX_OVERFLOW_AHEAD=
cmp -s "$tmp/out" "$tmp/out.uncapped" || fail "empty overflow caps GITHUB_OUTPUT differs from absent"
cmp -s "$tmp/summary" "$tmp/summary.uncapped" || fail "empty overflow caps summary differs from absent"
diff -u "$tmp/stdout.uncapped" <(printf '%s\n' "$out") || fail "empty overflow caps stdout differs from absent"
cases=$((cases + 2))

# max-overflow-per-run alone (including 0): same 10-job state (uncapped 7 win, 3 ubuntu).
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win \
  POOL_MAX_OVERFLOW_PER_RUN=2
want_split "max-overflow-per-run=2 caps overflow at 2 (8 win, 2 ubuntu)" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["win","win","win","win","win","win","win","win","ubuntu","ubuntu"]' \
  "1.0" \
  "split 10 heavy: 8 win (finish 5.0), 2 ubuntu (finish 4.4) (slowdown)"
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win \
  POOL_MAX_OVERFLOW_PER_RUN=1
want_split "max-overflow-per-run=1 caps overflow at 1 (9 win, 1 ubuntu)" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy"]' \
  '["win","win","win","win","win","win","win","win","win","ubuntu"]' \
  "1.0" \
  "split 10 heavy: 9 win (finish 5.0), 1 ubuntu (finish 2.2) (slowdown)"
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win \
  POOL_MAX_OVERFLOW_PER_RUN=0
want_split "max-overflow-per-run=0 keeps all 10 heavy jobs on available prefer" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy"]' \
  '["win","win","win","win","win","win","win","win","win","win"]' \
  "1.0" \
  "win finish 5.0 < ubuntu 13.2 (slowdown)"
# mode=pool also honours max-overflow-per-run when prefer is accepting.
pick POOL_MODE=pool POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win \
  POOL_MAX_OVERFLOW_PER_RUN=2
want_split "max-overflow-per-run=2 in mode pool" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["win","win","win","win","win","win","win","win","ubuntu","ubuntu"]' \
  "1.0" \
  "split 10 heavy: 8 win (finish 5.0), 2 ubuntu (finish 4.4) (slowdown)"
# Without slowdown (fill=prefer): max-overflow-per-run caps overflow to non-prefer.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=5' 'classes.heavy.busy=4'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=0'
pick POOL_SPLIT_HEAVY=true POOL_FILL=prefer POOL_PREFER=win POOL_HEAVY_JOBS=4 POOL_MAX_OVERFLOW_PER_RUN=1
want_split "max-overflow-per-run=1 without slowdown (fill prefer)" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy"]' \
  '["win","win","win","ubuntu"]' \
  "1.0" \
  "split 4 heavy: 3 win (finish 2.0), 1 ubuntu (finish 1.0) (fill prefer)"
# When prefer is slower (ubuntu=2.2), capping overflow to win still keeps fastest-first sort order (win then ubuntu).
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=0'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=0'
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=4 POOL_PREFER=ubuntu POOL_MAX_OVERFLOW_PER_RUN=1
want_split "max-overflow-per-run=1 with slower prefer keeps fastest-first sort" ubuntu \
  '["pool-win-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["win","ubuntu","ubuntu","ubuntu"]' \
  "2.2" \
  "split 4 heavy: 1 win (finish 1.0), 3 ubuntu (finish 4.4) (slowdown)"
[[ "$heavy" == '"pool-win-heavy"' ]] || fail "slower prefer cap: runs_on_heavy $heavy"

# max-overflow-ahead alone: counts waiting jobs ahead before placement, max(0, ahead - slots) <= N (inclusive).
# Running jobs occupying slots do NOT count against max-overflow-ahead.
# Idle slot with busy workers: win (2 slots, 2 busy, 10 queued), ubuntu (3 slots, 2 busy, 0 queued).
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=10'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.slots=3' 'classes.heavy.busy=2' 'classes.heavy.queued=0'
# Both jobs see 0 waiting ahead on ubuntu (k=1: max(0,2-3)=0; k=2: max(0,3-3)=0) -> both go to ubuntu.
pick POOL_SPLIT_HEAVY=true POOL_HEAVY_JOBS=2 POOL_PREFER=win POOL_MAX_OVERFLOW_AHEAD=1
want_split "max-overflow-ahead=1 with idle slot and busy workers allows both jobs on ubuntu" ubuntu \
  '["pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["ubuntu","ubuntu"]' \
  "1.0" \
  "ubuntu has 1 free heavy slot(s)"
# 4 jobs with max-overflow-ahead=1: k=1 (0 waiting), k=2 (0 waiting), k=3 (1 waiting <= 1) -> ubuntu; k=4 (2 waiting > 1) -> win.
pick POOL_SPLIT_HEAVY=true POOL_HEAVY_JOBS=4 POOL_PREFER=win POOL_MAX_OVERFLOW_AHEAD=1
want_split "max-overflow-ahead=1 with idle slot stops after 1 waiting ahead (1 win, 3 ubuntu)" ubuntu \
  '["pool-win-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["win","ubuntu","ubuntu","ubuntu"]' \
  "1.0" \
  "split 4 heavy: 1 win (finish 7.0), 3 ubuntu (finish 2.0)"
# max-overflow-ahead=0 with idle slot: k=1 (0 waiting), k=2 (0 waiting) -> ubuntu; k=3 (1 waiting > 0) -> win.
pick POOL_SPLIT_HEAVY=true POOL_HEAVY_JOBS=3 POOL_PREFER=win POOL_MAX_OVERFLOW_AHEAD=0
want_split "max-overflow-ahead=0 allows free slot and 0-waiting placement, blocks when 1 waiting" ubuntu \
  '["pool-win-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["win","ubuntu","ubuntu"]' \
  "1.0" \
  "split 3 heavy: 1 win (finish 7.0), 2 ubuntu (finish 2.0)"
# Without slowdown, when prefer is full and non-prefer has a free slot but is blocked by max-overflow-per-run=0,
# reason does not falsely claim "pool full".
pick POOL_SPLIT_HEAVY=true POOL_HEAVY_JOBS=3 POOL_PREFER=win POOL_MAX_OVERFLOW_PER_RUN=0
want_split "max-overflow-per-run=0 without slowdown when non-prefer has free slot" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy"]' \
  '["win","win","win"]' \
  "1.0" \
  "queued on win (13 job(s) waiting, this run included; overflow capped)"
python3 -I - "$(grep '^::notice title=pool-pick::' <<<"$out" | sed 's/^::notice title=pool-pick:://')" <<'PY' || fail "overflow capped queued annotation does not match PICK_RE"
import re, sys
m = re.search(r"pool-pick: (?P<mode>[A-Za-z0-9_-]+) picks (?P<runner>[a-z0-9]+): (?P<reason>.*)", sys.argv[1])
assert m and m["mode"] == "auto" and m["runner"] == "win" and "overflow capped" in m["reason"], sys.argv[1]
PY

# Exactly N and N+1 waiting ahead (inclusive boundary): win (2 slots, 2 busy, 10 queued), ubuntu (2 slots, 2 busy).
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=10'
# ubuntu queued=2 -> exactly N=2 waiting ahead: max-overflow-ahead=2 allows 1 overflow job (then waiting=3 > 2).
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=2'
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=3 POOL_PREFER=win POOL_MAX_OVERFLOW_AHEAD=2
want_split "max-overflow-ahead=2 with exactly 2 waiting ahead allows 1 overflow job" win \
  '["pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy"]' \
  '["win","win","ubuntu"]' \
  "1.0" \
  "split 3 heavy: 2 win (finish 7.0), 1 ubuntu (finish 6.6) (slowdown)"
# ubuntu queued=3 -> N+1=3 waiting ahead: max-overflow-ahead=2 blocks all overflow.
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=3'
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=3 POOL_PREFER=win POOL_MAX_OVERFLOW_AHEAD=2
want_split "max-overflow-ahead=2 with 3 (N+1) waiting ahead blocks all overflow" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy"]' \
  '["win","win","win"]' \
  "1.0" \
  "win finish 8.0 < ubuntu 8.8 (slowdown)"
# max-overflow-ahead=0 with 1 waiting ahead blocks all overflow.
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=1'
pick POOL_SPLIT_HEAVY=true POOL_HEAVY_JOBS=2 POOL_PREFER=win POOL_MAX_OVERFLOW_AHEAD=0
want_split "max-overflow-ahead=0 with 1 waiting ahead blocks all overflow" win \
  '["pool-win-heavy","pool-win-heavy"]' \
  '["win","win"]' \
  "1.0" \
  "pool full, queued on win (12 job(s) waiting, this run included)"
# When max-overflow-ahead keeps all jobs on prefer even though non-prefer has a smaller whole-run finish,
# reason reports prefer's finish with overflow capped instead of naming the skipped host as faster.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=14'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=2'
# win finish for 4 jobs = ceil(20/2)=10.0; ubuntu finish = ceil(8/2)*2.2=8.8; ubuntu waiting=2 > 1.
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=4 POOL_PREFER=win \
  POOL_MAX_OVERFLOW_AHEAD=1
want_split "max-overflow-ahead=1 keeps all on slower-finish prefer without bogus reason" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy"]' \
  '["win","win","win","win"]' \
  "1.0" \
  "win finish 10.0 (slowdown, overflow capped)"
python3 -I - "$(grep '^::notice title=pool-pick::' <<<"$out" | sed 's/^::notice title=pool-pick:://')" <<'PY' || fail "overflow capped slowdown annotation does not match PICK_RE"
import re, sys
m = re.search(r"pool-pick: (?P<mode>[A-Za-z0-9_-]+) picks (?P<runner>[a-z0-9]+): (?P<reason>.*)", sys.argv[1])
assert m and m["mode"] == "auto" and m["runner"] == "win" and m["reason"] == "win finish 10.0 (slowdown, overflow capped)", sys.argv[1]
PY

# Both caps together on 2 hosts: whichever cap binds first stops overflow.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=5' 'classes.heavy.busy=5' 'classes.heavy.queued=15'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=0'
# Uncapped would be 6 win, 4 ubuntu. With per-run=2 and ahead=1:
# ubuntu busy=0 -> waiting=0 for first 3 placements, so per-run=2 binds first -> 8 win, 2 ubuntu.
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win \
  POOL_MAX_OVERFLOW_PER_RUN=2 POOL_MAX_OVERFLOW_AHEAD=1
want_split "both caps (per-run=2, ahead=1), ubuntu idle: per-run binds" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["win","win","win","win","win","win","win","win","ubuntu","ubuntu"]' \
  "1.0" \
  "split 10 heavy: 8 win (finish 6.0), 2 ubuntu (finish 2.2) (slowdown)"
# ubuntu busy=2, queued=1 (1 waiting ahead) -> k=1 sees 1 <= 1 -> ubuntu (now 2 waiting); k=2 sees 2 > 1 -> ahead=1 binds -> 9 win, 1 ubuntu.
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=1'
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win \
  POOL_MAX_OVERFLOW_PER_RUN=2 POOL_MAX_OVERFLOW_AHEAD=1
want_split "both caps (per-run=2, ahead=1), ubuntu 1 waiting: ahead binds" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy"]' \
  '["win","win","win","win","win","win","win","win","win","ubuntu"]' \
  "1.0" \
  "split 10 heavy: 9 win (finish 6.0), 1 ubuntu (finish 4.4) (slowdown)"
# ubuntu busy=2, queued=2 (2 waiting ahead > 1) -> ahead=1 blocks all overflow -> 10 win.
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=2'
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win \
  POOL_MAX_OVERFLOW_PER_RUN=2 POOL_MAX_OVERFLOW_AHEAD=1
want_split "both caps (per-run=2, ahead=1), ubuntu 2 waiting: zero overflow" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy"]' \
  '["win","win","win","win","win","win","win","win","win","win"]' \
  "1.0" \
  "win finish 6.0 < ubuntu 15.4 (slowdown)"

# Both caps together on 3 hosts: ubuntu skipped by ahead=1 (2 waiting), ubuntu2 takes 1 (0 waiting) then stopped by per-run=1.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=6'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=2'
var ubuntu2 status-valid-ubuntu-accepting.json 10 'host="ubuntu2"' 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=0'
pick POOL_HOSTS=win,ubuntu,ubuntu2 POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=1.5,ubuntu2=2.0 \
  POOL_HEAVY_JOBS=4 POOL_PREFER=win POOL_MAX_OVERFLOW_PER_RUN=1 POOL_MAX_OVERFLOW_AHEAD=1
want_split "both caps on 3 hosts: ubuntu skipped by ahead, ubuntu2 capped by per-run" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-ubuntu2-heavy"]' \
  '["win","win","win","ubuntu2"]' \
  "1.0" \
  "split 4 heavy: 3 win (finish 6.0), 1 ubuntu2 (finish 4.0) (slowdown)"
# 3 hosts with max-overflow-per-run=2 alone caps total overflow across ubuntu + ubuntu2 combined.
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=0'
var ubuntu2 status-valid-ubuntu-accepting.json 10 'host="ubuntu2"' 'repos=["example-app"]' 'classes.heavy.busy=0'
pick POOL_HOSTS=win,ubuntu,ubuntu2 POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=1.5,ubuntu2=2.0 \
  POOL_HEAVY_JOBS=5 POOL_PREFER=win POOL_MAX_OVERFLOW_PER_RUN=2
want_split "max-overflow-per-run=2 caps combined overflow across 2 non-prefer hosts" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["win","win","win","ubuntu","ubuntu"]' \
  "1.0" \
  "split 5 heavy: 3 win (finish 6.0), 2 ubuntu (finish 1.5) (slowdown)"
rm -f "$tmp/var-ubuntu2.body"

# Single-job and whole-run auto/pool heavy picks also enforce both caps when prefer is available.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=10'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=3'
# Uncapped single-job pick goes to ubuntu (smaller backlog).
pick POOL_SPLIT_HEAVY=true POOL_HEAVY_JOBS=1 POOL_PREFER=win
want_split "single-job uncapped goes to ubuntu" ubuntu \
  '["pool-ubuntu-heavy"]' '["ubuntu"]' "1.0" \
  "pool full, queued on ubuntu (4 job(s) waiting, this run included)"
# max-overflow-ahead=1 excludes ubuntu (3 waiting > 1) for both heavy-jobs=1 (split-heavy true/false) and heavy-jobs=2.
pick POOL_SPLIT_HEAVY=true POOL_HEAVY_JOBS=1 POOL_PREFER=win POOL_MAX_OVERFLOW_AHEAD=1
want_split "single-job split-heavy=true max-overflow-ahead=1 stays on prefer win" win \
  '["pool-win-heavy"]' '["win"]' "1.0" \
  "pool full, queued on win (11 job(s) waiting, this run included)"
pick POOL_SPLIT_HEAVY=false POOL_HEAVY_JOBS=1 POOL_PREFER=win POOL_MAX_OVERFLOW_AHEAD=1
want_split "single-job split-heavy=false max-overflow-ahead=1 stays on prefer win" win \
  '["pool-win-heavy"]' '["win"]' "1.0" \
  "pool full, queued on win (11 job(s) waiting, this run included)"
pick POOL_SPLIT_HEAVY=true POOL_HEAVY_JOBS=2 POOL_PREFER=win POOL_MAX_OVERFLOW_AHEAD=1
want_split "two-job split-heavy=true max-overflow-ahead=1 stays on prefer win" win \
  '["pool-win-heavy","pool-win-heavy"]' '["win","win"]' "1.0" \
  "pool full, queued on win (12 job(s) waiting, this run included)"
# Single-job inclusive boundary: exactly N=3 waiting allows ubuntu; N=2 (3 waiting > 2) stays on win.
pick POOL_HEAVY_JOBS=1 POOL_PREFER=win POOL_MAX_OVERFLOW_AHEAD=3
want_split "single-job max-overflow-ahead=3 with 3 waiting allows ubuntu" ubuntu \
  '["pool-ubuntu-heavy"]' '["ubuntu"]' "1.0" \
  "pool full, queued on ubuntu (4 job(s) waiting, this run included)"
pick POOL_HEAVY_JOBS=1 POOL_PREFER=win POOL_MAX_OVERFLOW_AHEAD=2
want_split "single-job max-overflow-ahead=2 with 3 waiting stays on win" win \
  '["pool-win-heavy"]' '["win"]' "1.0" \
  "pool full, queued on win (11 job(s) waiting, this run included)"
# mode=pool also enforces max-overflow-ahead on single-job pick.
pick POOL_MODE=pool POOL_HEAVY_JOBS=1 POOL_PREFER=win POOL_MAX_OVERFLOW_AHEAD=1
want_split "single-job mode pool max-overflow-ahead=1 stays on win" win \
  '["pool-win-heavy"]' '["win"]' "1.0" \
  "pool full, queued on win (11 job(s) waiting, this run included)"
# Ordinary auto single-job and multi-job whole-run without slowdown when ubuntu has free slots:
# max-overflow-per-run=0 keeps jobs on full win and reports all heavy jobs + existing queue.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=0'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=0'
pick POOL_PREFER=win POOL_MAX_OVERFLOW_PER_RUN=0
want_split "single-job max-overflow-per-run=0 keeps job on full win when ubuntu has room" win \
  '["pool-win-heavy"]' '["win"]' "1.0" \
  "queued on win (1 job(s) waiting, this run included; overflow capped)"
pick POOL_PREFER=win POOL_MAX_OVERFLOW_PER_RUN=1
want_split "single-job max-overflow-per-run=1 allows overflow to ubuntu" ubuntu \
  '["pool-ubuntu-heavy"]' '["ubuntu"]' "1.0" \
  "ubuntu has 2 free heavy slot(s)"
pick POOL_SPLIT_HEAVY=false POOL_HEAVY_JOBS=3 POOL_PREFER=win POOL_MAX_OVERFLOW_PER_RUN=0
want_split "multi-job whole-run max-overflow-per-run=0 counts all 3 heavy jobs in capped queue reason" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy"]' '["win","win","win"]' "1.0" \
  "queued on win (3 job(s) waiting, this run included; overflow capped)"
says "multi-job whole-run capped queue annotation" notice \
  "pool-pick: auto picks win: queued on win (3 job(s) waiting, this run included; overflow capped)"
grep -qxF "    pool-pick: auto picks win: queued on win (3 job(s) waiting, this run included; overflow capped)" "$tmp/summary" ||
  fail "multi-job whole-run capped queue summary: $(cat "$tmp/summary")"
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=5'
pick POOL_SPLIT_HEAVY=false POOL_HEAVY_JOBS=3 POOL_PREFER=win POOL_MAX_OVERFLOW_PER_RUN=0
want_split "multi-job whole-run max-overflow-per-run=0 counts existing queue plus 3 heavy jobs" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy"]' '["win","win","win"]' "1.0" \
  "queued on win (8 job(s) waiting, this run included; overflow capped)"
says "multi-job whole-run queued+existing capped annotation" notice \
  "pool-pick: auto picks win: queued on win (8 job(s) waiting, this run included; overflow capped)"
grep -qxF "    pool-pick: auto picks win: queued on win (8 job(s) waiting, this run included; overflow capped)" "$tmp/summary" ||
  fail "multi-job whole-run queued+existing capped summary: $(cat "$tmp/summary")"
cases=$((cases + 2))

# Whole-run (split-heavy=false) checks last job's waiting count: max(0, ahead + heavy-jobs - 1 - slots) <= N.
# Both hosts 2/2 busy, win queued=10, ubuntu queued=0, heavy-jobs=3 -> last job on ubuntu sees 2 waiting ahead.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=10'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=0'
for m in auto pool; do
  pick POOL_MODE="$m" POOL_SPLIT_HEAVY=false POOL_HEAVY_JOBS=3 POOL_PREFER=win \
    POOL_MAX_OVERFLOW_PER_RUN=3 POOL_MAX_OVERFLOW_AHEAD=0
  want_split "whole-run ($m) max-overflow-ahead=0 keeps 3-job run on win (last job would see 2 waiting)" win \
    '["pool-win-heavy","pool-win-heavy","pool-win-heavy"]' '["win","win","win"]' "1.0" \
    "pool full, queued on win (11 job(s) waiting, this run included)"
  pick POOL_MODE="$m" POOL_SPLIT_HEAVY=false POOL_HEAVY_JOBS=3 POOL_PREFER=win \
    POOL_MAX_OVERFLOW_PER_RUN=3 POOL_MAX_OVERFLOW_AHEAD=1
  want_split "whole-run ($m) max-overflow-ahead=1 with last job at N+1=2 waiting stays on win" win \
    '["pool-win-heavy","pool-win-heavy","pool-win-heavy"]' '["win","win","win"]' "1.0" \
    "pool full, queued on win (11 job(s) waiting, this run included)"
  pick POOL_MODE="$m" POOL_SPLIT_HEAVY=false POOL_HEAVY_JOBS=3 POOL_PREFER=win \
    POOL_MAX_OVERFLOW_PER_RUN=3 POOL_MAX_OVERFLOW_AHEAD=2
  want_split "whole-run ($m) max-overflow-ahead=2 with last job at N=2 waiting allows ubuntu" ubuntu \
    '["pool-ubuntu-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' '["ubuntu","ubuntu","ubuntu"]' "1.0" \
    "pool full, queued on ubuntu (1 job(s) waiting, this run included)"
done
# Whole-run with free slots on ubuntu (2 slots, 0 busy -> free=2), heavy-jobs=4 -> last job sees max(0, 4-1-2)=1 waiting.
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=0' 'classes.heavy.queued=0'
for m in auto pool; do
  pick POOL_MODE="$m" POOL_SPLIT_HEAVY=false POOL_HEAVY_JOBS=4 POOL_PREFER=win POOL_MAX_OVERFLOW_AHEAD=0
  want_split "whole-run ($m) idle ubuntu, heavy-jobs=4, ahead=0 (last job N+1=1 waiting) stays on win" win \
    '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy"]' '["win","win","win","win"]' "1.0" \
    "queued on win (14 job(s) waiting, this run included; overflow capped)"
  pick POOL_MODE="$m" POOL_SPLIT_HEAVY=false POOL_HEAVY_JOBS=4 POOL_PREFER=win POOL_MAX_OVERFLOW_AHEAD=1
  want_split "whole-run ($m) idle ubuntu, heavy-jobs=4, ahead=1 (last job N=1 waiting) allows ubuntu" ubuntu \
    '["pool-ubuntu-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' '["ubuntu","ubuntu","ubuntu","ubuntu"]' "1.0" \
    "ubuntu has 2 free heavy slot(s)"
done

# Whole-run (split-heavy=false) with slowdown and heavy-jobs=9 enforces both caps.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=16'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=0'
# Uncapped whole-run goes to ubuntu (11.0 < 14.0).
pick POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9 POOL_PREFER=win
wantr "whole-run uncapped goes to ubuntu" ubuntu "ubuntu finish 11.0 < win 14.0 (slowdown)"
# max-overflow-per-run < 9 (including 0, 1, 8) keeps the indivisible 9-job run on prefer win.
for cap in 0 1 8; do
  pick POOL_SPLIT_HEAVY=false POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9 POOL_PREFER=win \
    POOL_MAX_OVERFLOW_PER_RUN="$cap"
  wantr "whole-run max-overflow-per-run=$cap keeps 9 jobs on win" win "win finish 14.0 (slowdown, overflow capped)"
done
# max-overflow-per-run=9 allows the 9-job run to overflow to ubuntu.
pick POOL_SPLIT_HEAVY=false POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9 POOL_PREFER=win \
  POOL_MAX_OVERFLOW_PER_RUN=9
wantr "whole-run max-overflow-per-run=9 allows 9 jobs on ubuntu" ubuntu "ubuntu finish 11.0 < win 14.0 (slowdown)"
# mode=pool whole-run also honours max-overflow-per-run.
pick POOL_MODE=pool POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9 POOL_PREFER=win POOL_MAX_OVERFLOW_PER_RUN=1
wantr "whole-run mode pool max-overflow-per-run=1 stays on win" win "win finish 14.0 (slowdown, overflow capped)"
# Whole-run max-overflow-ahead boundary with slowdown: ubuntu 2/2 busy, 1 queued (free=-1), heavy-jobs=9 ->
# last job sees max(0, 9 - 1 - (-1)) = 9 waiting ahead: ahead=9 allows ubuntu, ahead=8 keeps on win.
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=1'
for m in auto pool; do
  pick POOL_MODE="$m" POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9 POOL_PREFER=win POOL_MAX_OVERFLOW_AHEAD=9
  wantr "whole-run ($m) max-overflow-ahead=9 with last job at N=9 waiting allows ubuntu" ubuntu \
    "ubuntu finish 13.2 < win 14.0 (slowdown)"
  pick POOL_MODE="$m" POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=9 POOL_PREFER=win POOL_MAX_OVERFLOW_AHEAD=8
  wantr "whole-run ($m) max-overflow-ahead=8 with last job at N+1=9 waiting stays on win" win \
    "win finish 14.0 (slowdown, overflow capped)"
done
# Whole-run with 3 hosts: ubuntu (free=-2, last job 10 waiting) excluded by ahead=9, ubuntu2 (free=-1, last job 9 waiting) wins.
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=20'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=2'
var ubuntu2 status-valid-ubuntu-accepting.json 10 'host="ubuntu2"' 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=1'
pick POOL_HOSTS=win,ubuntu,ubuntu2 POOL_SLOWDOWN=ubuntu=1.5,ubuntu2=2.0 POOL_HEAVY_JOBS=9 POOL_PREFER=win \
  POOL_MAX_OVERFLOW_AHEAD=9
wantr "whole-run 3 hosts: ubuntu skipped by ahead, ubuntu2 wins" ubuntu2 \
  "ubuntu2 finish 12.0 < win 16.0 (slowdown, overflow capped)"
rm -f "$tmp/var-ubuntu2.body"

# Light-only workflow and pinned host mode are unaffected by heavy overflow caps (even 0).
reset
var win status-valid-win-accepting.json 10 'classes.light.slots=2' 'classes.light.busy=2'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.light.slots=2' 'classes.light.busy=0'
pick POOL_CLASSES=light POOL_PREFER=win POOL_MAX_OVERFLOW_PER_RUN=0 POOL_MAX_OVERFLOW_AHEAD=0
want "light-only workflow ignores heavy overflow caps" ubuntu
pick POOL_MODE=ubuntu POOL_PREFER=win POOL_MAX_OVERFLOW_PER_RUN=0 POOL_MAX_OVERFLOW_AHEAD=0
want "pinned host mode ignores overflow caps" ubuntu

# Prefer unavailable: both caps (including 0) are automatically disabled (offline, paused, held, draining, xl slots==0, unlisted).
for case_spec in \
  "offline|status-valid-win-accepting.json|121|" \
  "paused|status-valid-win-paused.json|10|" \
  "held|status-valid-win-held.json|10|" \
  "draining|status-valid-win-accepting.json|10|state=\"draining\"" \
  "xl-slots-0|status-valid-win-accepting.json|10|classes.heavy.slots=0" \
  "unlisted|status-valid-win-accepting.json|10|repos=[\"pool-canary\"]"; do
  IFS='|' read -r label fixture age patch <<<"$case_spec"
  reset
  if [[ -n "$patch" ]]; then
    var win "$fixture" "$age" "$patch"
  else
    var win "$fixture" "$age"
  fi
  var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=1'
  pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=4 POOL_PREFER=win \
    POOL_MAX_OVERFLOW_PER_RUN=0 POOL_MAX_OVERFLOW_AHEAD=0
  want_split "prefer unavailable ($label): zero overflow caps disabled (split-heavy), all 4 go to ubuntu" ubuntu \
    '["pool-ubuntu-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
    '["ubuntu","ubuntu","ubuntu","ubuntu"]' \
    "2.2" \
    "ubuntu finish 8.8 (slowdown)"
done
# Prefer unavailable with whole-run (split-heavy=false) also ignores zero caps.
pick POOL_SPLIT_HEAVY=false POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=4 POOL_PREFER=win \
  POOL_MAX_OVERFLOW_PER_RUN=0 POOL_MAX_OVERFLOW_AHEAD=0
want_split "prefer unavailable: zero overflow caps disabled (whole-run), all 4 go to ubuntu" ubuntu \
  '["pool-ubuntu-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy","pool-ubuntu-heavy"]' \
  '["ubuntu","ubuntu","ubuntu","ubuntu"]' \
  "2.2" \
  "ubuntu finish 8.8 (slowdown)"

# Capping overflow pushes more waiting jobs onto prefer; they queue there.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=5' 'classes.heavy.busy=5' 'classes.heavy.queued=8'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2'
# Uncapped: 8 win (waiting=16), 2 ubuntu (waiting=2). With max-overflow-per-run=1: 9 win (waiting=17), 1 ubuntu (waiting=1).
pick POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=10 POOL_PREFER=win \
  POOL_MAX_OVERFLOW_PER_RUN=1
want_split "max-overflow-per-run=1, 17 waiting on win" win \
  '["pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-win-heavy","pool-ubuntu-heavy"]' \
  '["win","win","win","win","win","win","win","win","win","ubuntu"]' \
  "1.0" \
  "split 10 heavy: 9 win (finish 5.0), 1 ubuntu (finish 4.4) (slowdown)"

# Fast lane takes precedence over split-heavy and both overflow caps (including 0).
fake_date="Fri, 18 Dec 2026 12:00:00 GMT"
fast_reset
pick "${marked[@]}" POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=4 POOL_PREFER=win \
  POOL_MAX_OVERFLOW_PER_RUN=0 POOL_MAX_OVERFLOW_AHEAD=0
want_split "bounded overflow: fast lane still takes precedence" win \
  '["pool-win-heavy-fast","pool-win-heavy-fast","pool-win-heavy-fast","pool-win-heavy-fast"]' \
  '["win","win","win","win"]' \
  "1.0" \
  "fast lane: feat/urgent-fix is marked, win takes its heavy jobs on pool-win-heavy-fast (heavy slots full, it takes the next free one)"
fake_date="Wed, 18 Nov 2026 03:00:00 GMT"

### Rate limit: a short one is waited out and the same request sent again; a
### long one fails with the time it ends. Nothing here sleeps: pick.py runs with
### a stand-in time.sleep that records the seconds.
cat > "$tmp/no-sleep.py" <<'PY'
import os, runpy, sys, time
real = time.sleep
def sleep(seconds):
    if seconds < 1:   # subprocess polls its child in milliseconds
        return real(seconds)
    with open(os.path.join(os.environ["FAKE_QUEUE"], "sleeps"), "a", encoding="utf-8") as f:
        f.write(f"{seconds}\n")
time.sleep = sleep
runpy.run_path(sys.argv[1], run_name="__main__")
PY
now="$(python3 -I -c 'import email.utils, sys; print(int(email.utils.parsedate_to_datetime(sys.argv[1]).timestamp()))' "$fake_date")"
queue="$(mktemp -d "$tmp/queue.XXXXXX")"
queued=100
# refuse ROUTE STATUS MESSAGE [HEADER ...]: ROUTE's next answer, once, before
# those of its files; later calls add later answers. SAID- marks what pick.py must not print.
refuse() {
  local route="$1" status="$2" message="$3" n
  shift 3
  queued=$((queued + 1))
  n="$queue/$route.$queued"
  printf '%s' "$status" > "$n.status"
  printf '{"message":"%s SAID-message"}' "$message" > "$n.body"
  printf '%s\r\n' "x-github-request-id: SAID-header" "$@" > "$n.head"
}
# answer ROUTE: like refuse, but a 200 with what ROUTE's body file holds now.
answer() {
  refuse "$1" 200 ""
  cp "$tmp/$1.body" "$queue/$1.$queued.body"
}
used_up="API rate limit exceeded for user ID 1."
secondary="You have exceeded a secondary rate limit."
forbidden="Resource not accessible by personal access token"
# limited [VAR=VALUE ...]: pick with the queued answers and the stand-in sleep;
# sets slept ("30 60"). The next case starts with an empty queue.
limited() {
  entry=("$tmp/no-sleep.py" "$here/pick.py")
  pick FAKE_QUEUE="$queue" "$@"
  entry=("$here/pick.py")
  slept=""
  if [[ -f "$queue/sleeps" ]]; then slept="$(paste -sd' ' "$queue/sleeps")"; fi
  ! grep -qE 'SAID-|sekrit' <<<"$out" || fail "a message, a header or the token was printed"$'\n'"$out"
  ! grep -qE 'SAID-|sekrit' "$tmp/out" "$tmp/summary" || fail "a message, a header or the token is in the outputs or the summary"
  queue="$(mktemp -d "$tmp/queue.XXXXXX")"
}
# slept_for CASE "SECONDS ...": the waits, each announced by one notice.
slept_for() {
  local want=0
  [[ "$slept" == "$2" ]] || fail "$1: slept '$slept', want '$2'"$'\n'"$out"
  if [[ -n "$2" ]]; then want="$(wc -w <<<"$2" | tr -d ' ')"; fi
  [[ "$(grep -c '^::notice title=pool-pick::GitHub API rate limit exceeded (HTTP 4[0-9]*): waiting ' <<<"$out" || true)" == "$want" ]] ||
    fail "$1: not $want waiting notice(s)"$'\n'"$out"
}
asked() { [[ "$(grep -cF -- "$2" "$tmp/urls")" == "$3" ]] || fail "$1: $2 not asked $3 time(s): $(cat "$tmp/urls")"; }
stale_hosts() {
  var win status-valid-win-accepting.json 121
  var ubuntu status-valid-ubuntu-accepting.json 121 'repos=["pool-canary","example-app"]'
}
# picked_by_status CASE RUNNER WHY: runner list rate-limited, picked by fresh
# accepting status with one-line warning annotation, summary, and reason output.
picked_by_status() {
  want "$1" "$2"
  says "$1" warning "pool-pick: "
  says "$1" warning "; picked by status: $3"
  [[ "$reason" == *"; picked by status: $3"* ]] || fail "$1: reason '$reason' missing '; picked by status: $3'"
  grep -qF "; picked by status: $3" "$tmp/summary" || fail "$1: not in the summary: $(cat "$tmp/summary")"
  python3 -I - "$(grep '^::warning title=pool-pick::pool-pick: ' <<<"$out" | sed 's/^::warning title=pool-pick:://')" "$2" <<'PY' || fail "$1: warning does not match PICK_RE"
import re, sys
m = re.fullmatch(r"pool-pick: (?P<mode>[A-Za-z0-9_-]+) picks (?P<runner>[a-z0-9]+): (?P<reason>[^\n\r]*)", sys.argv[1])
assert m and m["runner"] == sys.argv[2] and "; picked by status: " in m["reason"], sys.argv[1]
PY
}

# Used up, back soon: every request that must succeed waits, then the pick is the usual one.
for route in var-win var-ubuntu repo-runners group-runners; do
  for status in 403 429; do
    reset
    refuse "$route" "$status" "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 30))"
    limited
    want "$route used up ($status), back in 30s" ubuntu
    slept_for "$route used up ($status), back in 30s" 30
    [[ "$reason" == "ubuntu has 2 free heavy slot(s)" ]] || fail "$route used up ($status): reason '$reason'"
    grep -qxF "::notice title=pool-pick::GitHub API rate limit exceeded (HTTP $status): waiting 30s, until 2026-11-18 03:00:30 UTC, then asking again (30s of at most 300s in this pick)" <<<"$out" ||
      fail "$route used up ($status): the notice is wrong"$'\n'"$out"
    says "$route used up ($status)" notice "pool-pick: auto picks ubuntu: "
  done
done
# The edge: 300 seconds are waited, 301 are not.
reset
refuse repo-runners 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 300))"
limited
want "back in 300s" ubuntu
slept_for "back in 300s" 300
# A status itself rate-limited beyond 300s fails and says the quota is why, even when another host was read.
for route in var-win:"status unreadable: win" var-ubuntu:"status unreadable: ubuntu"; do
  reset
  refuse "${route%%:*}" 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 301))"
  limited
  refused "${route%%:*} back in 301s" "${route#*:} GitHub API rate limit exceeded (HTTP 403), not a fault in the code: it ends at 2026-11-18 03:05:01 UTC, re-run all jobs after that (a pick waits at most 300s in all, 0s used)"
  slept_for "${route%%:*} back in 301s" ""
  grep -qF "it ends at 2026-11-18 03:05:01 UTC, re-run all jobs after that" "$tmp/summary" || fail "back in 301s: not in the summary"
done
# Runner list rate-limited beyond 300s: fresh accepting status picks by status; stale status fails as before.
for route in repo-runners:"the repository runner list" group-runners:"the runner group 42 list"; do
  list="${route%%:*}"
  what="${route#*:}"
  unread=""
  if [[ "$list" == repo-runners ]]; then unread="; the runner group list was not read"; fi
  for status in 403 429; do
    reset
    refuse "$list" "$status" "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 301))"
    limited
    picked_by_status "$list back in 301s ($status), fresh accepting" ubuntu "GitHub API rate limit exceeded (HTTP $status) on $what$unread"
    slept_for "$list back in 301s ($status), fresh accepting" ""
    [[ "$heavy" == '"pool-ubuntu-heavy"' && "$light" == '"pool-ubuntu-light"' ]] || fail "$list 301s: runs_on $(cat "$tmp/out")"
    if [[ "$list" == repo-runners ]]; then
      [[ "$calls" == 3 ]] || fail "$list 301s: expected 3 requests, got $calls"
    else
      [[ "$calls" == 4 ]] || fail "$list 301s: expected 4 requests, got $calls"
      ! grep -qF "the runner group list was not read" <<<"$out" || fail "$list 301s: falsely said group list was not read"$'\n'"$out"
    fi
  done
  reset
  stale_hosts
  refuse "$list" 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 301))"
  limited
  refused "$list back in 301s, stale status" "$what unreadable: GitHub API rate limit exceeded (HTTP 403), not a fault in the code: it ends at 2026-11-18 03:05:01 UTC, re-run all jobs after that (a pick waits at most 300s in all, 0s used); cannot pick by status (win: offline (status 121s old); ubuntu: offline (status 121s old))"
  slept_for "$list back in 301s, stale status" ""
  grep -qF "it ends at 2026-11-18 03:05:01 UTC, re-run all jobs after that" "$tmp/summary" || fail "$list back in 301s stale: not in the summary"
done
# A missing permission is no rate limit: fails at once, even with fresh accepting statuses.
for list in repo-runners:"the repository runner list" group-runners:"the runner group 42 list"; do
  route="${list%%:*}"
  what="${list#*:}"
  for left in "x-ratelimit-remaining: 4321" "x-other: 0"; do
    reset
    refuse "$route" 403 "$forbidden" "$left" "x-ratelimit-reset: $((now + 30))"
    limited
    refused "a missing permission on $route ($left)" "$what unreadable: request failed (HTTP 403)"
    slept_for "a missing permission on $route ($left)" ""
    if [[ "$route" == repo-runners ]]; then
      asked "a missing permission ($left)" /example-app/actions/runners 1
    else
      asked "a missing permission ($left)" /runner-groups/42/runners 1
    fi
  done
  # C1: 403 "Resource not accessible" carrying x-ratelimit-remaining: 0 never falls back to status:
  # reset beyond budget fails as on base (no fallback); reset inside budget waits, retries, and fails.
  reset
  refuse "$route" 403 "$forbidden" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 301))"
  limited
  refused "403 forbidden with remaining 0 on $route, reset beyond budget" "$what unreadable: GitHub API rate limit exceeded (HTTP 403), not a fault in the code: it ends at 2026-11-18 03:05:01 UTC, re-run all jobs after that (a pick waits at most 300s in all, 0s used)"
  ! grep -qF "cannot pick by status" <<<"$out" || fail "403 forbidden remaining 0 ($route): tried fallback"$'\n'"$out"
  slept_for "403 forbidden with remaining 0 on $route, reset beyond budget" ""
  reset
  refuse "$route" 403 "$forbidden" "x-ratelimit-remaining: 0"
  limited
  refused "403 forbidden with remaining 0 on $route, no reset" "$what unreadable: GitHub API rate limit exceeded (HTTP 403), not a fault in the code: GitHub did not say when it ends; re-run all jobs later"
  slept_for "403 forbidden with remaining 0 on $route, no reset" ""
  reset
  refuse "$route" 403 "$forbidden" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 30))"
  refuse "$route" 403 "$forbidden" "x-ratelimit-remaining: 4999"
  limited
  refused "403 forbidden with remaining 0 on $route, reset inside budget" "$what unreadable: request failed (HTTP 403)"
  slept_for "403 forbidden with remaining 0 on $route, reset inside budget" 30
  reset
  refuse "$route" 403 "$forbidden" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 30))"
  refuse "$route" 403 "$forbidden" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 301))"
  limited
  refused "403 forbidden with remaining 0 on $route, wait then beyond budget" "$what unreadable: GitHub API rate limit exceeded (HTTP 403), not a fault in the code: it ends at 2026-11-18 03:05:01 UTC, re-run all jobs after that (a pick waits at most 300s in all, 30s used)"
  slept_for "403 forbidden with remaining 0 on $route, wait then beyond budget" 30
done
# C2: repository runner list limited before runner group list is read: no extra request to the group list,
# and the warning states that the runner group list was not read (even when the group list would fail).
reset
runners group-runners 1 "self-hosted pool-ubuntu-heavy prod"
refuse repo-runners 429 "$secondary" "retry-after: 600"
limited
picked_by_status "repo list limited while group list has prod runner" ubuntu "GitHub API rate limit exceeded (HTTP 429) on the repository runner list; the runner group list was not read"
slept_for "repo list limited while group list has prod runner" ""
[[ "$calls" == 3 ]] || fail "C2 prod group: expected 3 requests, got $calls"
asked "C2 prod group" /runner-groups/42/runners 0
reset
http group-runners 403
refuse repo-runners 429 "$secondary" "retry-after: 600"
limited
picked_by_status "repo list limited while group list returns 403" ubuntu "GitHub API rate limit exceeded (HTTP 429) on the repository runner list; the runner group list was not read"
slept_for "repo list limited while group list returns 403" ""
[[ "$calls" == 3 ]] || fail "C2 403 group: expected 3 requests, got $calls"
asked "C2 403 group" /runner-groups/42/runners 0
# If the runner group list already passed after a wait and re-reading repo-runners then hits a limit,
# do not falsely claim the runner group list was not read.
reset
answer repo-runners
refuse repo-runners 429 "$secondary" "retry-after: 600"
refuse group-runners 429 "$secondary" "retry-after: 60"
limited
picked_by_status "repo list limited on re-read after group list passed" ubuntu "GitHub API rate limit exceeded (HTTP 429) on the repository runner list"
! grep -qF "the runner group list was not read" <<<"$out" || fail "C2 re-read: falsely said group list was not read"$'\n'"$out"
slept_for "repo list limited on re-read after group list passed" 60
# Secondary limits: short retry-after waits and reads the list; long or headerless falls back to fresh accepting status.
for status in 403 429; do
  reset
  refuse group-runners "$status" "$secondary" "Retry-After: 60" "x-ratelimit-remaining: 4321" "x-ratelimit-reset: $((now + 3000))"
  limited
  want "secondary limit ($status), retry-after 60" ubuntu
  slept_for "secondary limit ($status), retry-after 60" 60
  [[ "$reason" == "ubuntu has 2 free heavy slot(s)" ]] || fail "secondary limit 60s ($status): reason '$reason'"
done
for status in 403 429; do
  reset
  refuse group-runners "$status" "$secondary" "retry-after: 3600" "x-ratelimit-remaining: 4321"
  limited
  picked_by_status "secondary limit ($status), retry-after 3600, fresh accepting" ubuntu "GitHub API rate limit exceeded (HTTP $status) on the runner group 42 list"
  slept_for "secondary limit ($status), retry-after 3600, fresh accepting" ""
done
reset
stale_hosts
refuse group-runners 429 "$secondary" "retry-after: 3600"
limited
refused "secondary limit, retry-after 3600, stale status" "it ends at 2026-11-18 04:00:00 UTC, re-run all jobs after that"
slept_for "secondary limit, retry-after 3600, stale status" ""
# Both headers apply: the later end counts.
reset
refuse group-runners 403 "$used_up" "retry-after: 20" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 90))"
limited
want "retry-after 20 and a reset in 90s" ubuntu
slept_for "retry-after 20 and a reset in 90s" 90
# All waits of a pick share the 300 seconds, over different requests too.
reset
refuse repo-runners 429 "$secondary" "retry-after: 200"
refuse group-runners 429 "$secondary" "retry-after: 100"
limited
want "200s and 100s" ubuntu
slept_for "200s and 100s" "200 100"
reset
refuse repo-runners 429 "$secondary" "retry-after: 200"
refuse group-runners 429 "$secondary" "retry-after: 101"
limited
picked_by_status "200s and 101s, fresh accepting" ubuntu "GitHub API rate limit exceeded (HTTP 429) on the runner group 42 list"
slept_for "200s and 101s, fresh accepting" 200
asked "200s and 101s re-reads statuses" /POOL_STATUS_WIN 2
asked "200s and 101s re-reads statuses" /POOL_STATUS_UBUNTU 2
reset
stale_hosts
refuse repo-runners 429 "$secondary" "retry-after: 200"
refuse group-runners 429 "$secondary" "retry-after: 101"
limited
refused "200s and 101s, stale status" "the runner group 42 list unreadable: GitHub API rate limit exceeded (HTTP 429)"
says "200s and 101s, stale status" error "(a pick waits at most 300s in all, 200s used)"
slept_for "200s and 101s, stale status" 200
# The backoff counts the refusals of one request, not of the pick: 295 + 5 fits.
reset
refuse repo-runners 429 "$secondary" "retry-after: 295"
refuse group-runners 429 "$secondary" "retry-after: 5"
limited
want "295s and 5s" ubuntu
slept_for "295s and 5s" "295 5"
reset
refuse repo-runners 429 "$secondary" "retry-after: 295"
refuse group-runners 429 "$secondary" "retry-after: 6"
limited
picked_by_status "295s and 6s, fresh accepting" ubuntu "GitHub API rate limit exceeded (HTTP 429) on the runner group 42 list"
slept_for "295s and 6s, fresh accepting" 295
reset
stale_hosts
refuse repo-runners 429 "$secondary" "retry-after: 295"
refuse group-runners 429 "$secondary" "retry-after: 6"
limited
refused "295s and 6s, stale status" "the runner group 42 list unreadable: GitHub API rate limit exceeded (HTTP 429), not a fault in the code: it ends at 2026-11-18 03:00:06 UTC, re-run all jobs after that (a pick waits at most 300s in all, 295s used)"
slept_for "295s and 6s, stale status" 295
reset
refuse repo-runners 429 "$secondary" "retry-after: 0"
refuse group-runners 429 "$secondary" "retry-after: 0"
limited
want "two requests refused once each" ubuntu
slept_for "two requests refused once each" "5 5"
# The backoff is cut to what is left, so a limit that ends in time is always tried again.
reset
refuse repo-runners 429 "$secondary" "retry-after: 296"
refuse group-runners 429 "$secondary" "retry-after: 3"
limited
want "296s and 3s" ubuntu
slept_for "296s and 3s" "296 4"
# A limit that says it is over but is not: the waits grow, then with stale hosts the step fails
# and gives no time, because GitHub's is past and the backoff's is not GitHub's; with fresh
# accepting hosts it re-reads statuses and picks by status.
for header in "retry-after: 0" "x-ratelimit-reset: $now" "x-ratelimit-reset: $((now - 60))"; do
  reset
  stale_hosts
  for _ in $(seq 20); do refuse repo-runners 403 "$secondary" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $now" "$header"; done
  limited
  refused "a limit that never ends ($header), stale status" "the repository runner list unreadable: GitHub API rate limit exceeded (HTTP 403), not a fault in the code: cannot tell when it ends, by GitHub's headers it is over already; re-run all jobs later (a pick waits at most 300s in all, 300s used)"
  slept_for "a limit that never ends ($header), stale status" "5 10 20 40 80 145"
  asked "a limit that never ends ($header), stale status" /example-app/actions/runners 7
  ! grep '^::error' <<<"$out" | grep -q ' UTC' || fail "a limit that never ends ($header): the error gives a time"$'\n'"$out"
done
reset
for _ in $(seq 20); do refuse repo-runners 403 "$secondary" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $now" "retry-after: 0"; done
limited
picked_by_status "a limit that never ends, fresh accepting" ubuntu "GitHub API rate limit exceeded (HTTP 403) on the repository runner list; the runner group list was not read"
slept_for "a limit that never ends, fresh accepting" "5 10 20 40 80 145"
asked "a limit that never ends, fresh accepting" /POOL_STATUS_WIN 2
asked "a limit that never ends, fresh accepting" /POOL_STATUS_UBUNTU 2
# One that keeps moving: the time is still GitHub's last one, not the backoff's.
reset
stale_hosts
for _ in $(seq 20); do refuse repo-runners 429 "$secondary" "retry-after: 10"; done
limited
refused "a limit that keeps moving, stale status" "it ends at 2026-11-18 03:00:10 UTC, re-run all jobs after that (a pick waits at most 300s in all, 300s used)"
slept_for "a limit that keeps moving, stale status" "10 10 20 40 80 140"
# Without a usable header there is no wait; stale hosts fail naming the limit, fresh accepting hosts pick by status.
unknown_end_refused() {
  limited
  refused "$1" "the repository runner list unreadable: GitHub API rate limit exceeded (HTTP $2), not a fault in the code: GitHub did not say when it ends; re-run all jobs later"
  slept_for "$1" ""
  asked "$1" /example-app/actions/runners 1
}
for value in '' soon -5 1.5 12345678901 "$((now - 61))" "$((now + 30))x"; do
  reset
  stale_hosts
  refuse repo-runners 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $value"
  unknown_end_refused "x-ratelimit-reset '$value', stale status" 403
done
reset
stale_hosts
refuse repo-runners 403 "$used_up" "x-ratelimit-remaining: 0"
unknown_end_refused "no x-ratelimit-reset, stale status" 403
reset
refuse repo-runners 403 "$used_up" "x-ratelimit-remaining: 0"
limited
picked_by_status "no x-ratelimit-reset, fresh accepting" ubuntu "GitHub API rate limit exceeded (HTTP 403) on the repository runner list; the runner group list was not read"
slept_for "no x-ratelimit-reset, fresh accepting" ""
for value in '' soon -5 1.5 12345678901 "Wed, 18 Nov 2026 03:00:30 GMT"; do
  reset
  stale_hosts
  refuse repo-runners 429 "$secondary" "retry-after: $value"
  unknown_end_refused "retry-after '$value', stale status" 429
done
reset
stale_hosts
refuse repo-runners 403 "$secondary" "x-ratelimit-remaining: 4321"
unknown_end_refused "a secondary limit known by its message only, stale status" 403
reset
refuse repo-runners 403 "$secondary" "x-ratelimit-remaining: 4321"
limited
picked_by_status "a secondary limit known by its message only, fresh accepting" ubuntu "GitHub API rate limit exceeded (HTTP 403) on the repository runner list; the runner group list was not read"
slept_for "a secondary limit known by its message only, fresh accepting" ""
asked "a secondary limit known by its message only, fresh accepting" /example-app/actions/runners 1
reset
refuse repo-runners 429 "Too Many Requests" "x-ratelimit-remaining: 4321"
limited
picked_by_status "429 without retry-after or secondary wording, fresh accepting" ubuntu "GitHub API rate limit exceeded (HTTP 429) on the repository runner list; the runner group list was not read"
slept_for "429 without retry-after or secondary wording, fresh accepting" ""
for header in "x-ratelimit-remaining: none" "x-ratelimit-remaining: 00" "retry-after: soon"; do
  reset
  refuse repo-runners 403 "$forbidden" "$header" "x-ratelimit-reset: $((now + 30))"
  limited
  refused "403 with '$header'" "the repository runner list unreadable: request failed (HTTP 403)"
  slept_for "403 with '$header'" ""
done
# 403 without any rate-limit headers or JSON body fails at once, never picks by status.
reset
http repo-runners 403
printf 'Forbidden' > "$tmp/repo-runners.body"
pick
refused "plain 403 non-JSON body" "the repository runner list unreadable: request failed (HTTP 403)"
# 401 (bad token) fails at once even with rate-limit headers, never picks by status.
reset
refuse repo-runners 401 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 301))"
limited
refused "HTTP 401 with a used up quota" "the repository runner list unreadable: request failed (HTTP 401)"
slept_for "HTTP 401 with a used up quota" ""
# Another status is no limit, whatever its headers say.
reset
refuse repo-runners 500 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 30))"
limited
refused "HTTP 500 with a used up quota" "request failed (HTTP 500)"
slept_for "HTTP 500 with a used up quota" ""
# Rate limit + not accepting (paused, held, draining, unlisted, slotless): never picks by status.
for state in paused held draining; do
  reset
  var win status-valid-win-accepting.json 10 "state=\"$state\""
  var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' "state=\"$state\""
  refuse repo-runners 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 600))"
  limited
  refused "primary limit + both hosts $state" "cannot pick by status (win: $state; ubuntu: $state)"
  slept_for "primary limit + both hosts $state" ""
  reset
  var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' "state=\"$state\""
  refuse repo-runners 403 "$secondary" "x-ratelimit-remaining: 4321"
  limited POOL_MODE=ubuntu
  refused "secondary limit + pinned host $state" "cannot pick by status (ubuntu: $state)"
  slept_for "secondary limit + pinned host $state" ""
done
# Pinned mode: fresh accepting host picks by status; stale host fails.
reset
refuse repo-runners 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 600))"
limited POOL_MODE=ubuntu
picked_by_status "primary limit + pinned fresh accepting ubuntu" ubuntu "GitHub API rate limit exceeded (HTTP 403) on the repository runner list; the runner group list was not read"
[[ "$calls" == 2 ]] || fail "pinned fallback: expected 2 requests, got $calls"
reset
var ubuntu status-valid-ubuntu-accepting.json 121 'repos=["example-app"]'
refuse repo-runners 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 600))"
limited POOL_MODE=ubuntu
refused "primary limit + pinned stale ubuntu" "cannot pick by status (ubuntu: offline (status 121s old))"
# One host stale + one host paused: no accepting host, refuses.
reset
var win status-valid-win-accepting.json 121
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'state="paused"'
refuse repo-runners 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 600))"
limited
refused "primary limit + one stale, one paused" "cannot pick by status (win: offline (status 121s old); ubuntu: paused)"
# One host fresh accepting + one host stale/paused: picks the fresh accepting host.
reset
var ubuntu status-valid-ubuntu-accepting.json 121 'repos=["example-app"]'
refuse repo-runners 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 600))"
limited
picked_by_status "primary limit + win fresh accepting, ubuntu stale" win "GitHub API rate limit exceeded (HTTP 403) on the repository runner list; the runner group list was not read"
# Full pool with fresh accepting hosts still picks by status (queues on pool, never GitHub-hosted).
reset
var win status-valid-win-accepting.json 10 'classes.heavy.queued=2'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.heavy.queued=1'
refuse repo-runners 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 600))"
limited
picked_by_status "primary limit + full pool accepting" ubuntu "GitHub API rate limit exceeded (HTTP 403) on the repository runner list; the runner group list was not read"
[[ "$reason" == "pool full, queued on ubuntu (2 job(s) waiting, this run included); picked by status: GitHub API rate limit exceeded (HTTP 403) on the repository runner list; the runner group list was not read" ]] ||
  fail "full pool fallback reason: '$reason'"
# Unlisted repo or 0 heavy slots (xl borrow) cannot pick by status for heavy,light; light-only can.
reset
var win status-valid-win-accepting.json 10 'repos=["pool-canary"]'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["pool-canary"]'
refuse repo-runners 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 600))"
limited
refused "primary limit + unlisted repo" "cannot pick by status (win: repo not in repos; ubuntu: repo not in repos)"
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=0' 'classes.heavy.busy=0'
var ubuntu status-valid-ubuntu-accepting.json 121 'repos=["example-app"]'
refuse repo-runners 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 600))"
limited
refused "primary limit + 0 heavy slots on win, ubuntu stale" "cannot pick by status (win: no heavy slot; ubuntu: offline (status 121s old))"
refuse repo-runners 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 600))"
limited POOL_CLASSES=light
picked_by_status "primary limit + light-only workflow with win light slots" win "GitHub API rate limit exceeded (HTTP 403) on the repository runner list; the runner group list was not read"
# Rule 6 (mode pool, slowdown, split-heavy) and Rule 9 (light move) work when picking by status.
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=0' 'classes.light.busy=2'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=2' 'classes.light.busy=0'
refuse repo-runners 429 "$secondary" "retry-after: 600"
limited POOL_MODE=pool POOL_PREFER=win POOL_FILL=prefer
picked_by_status "secondary limit + mode pool + light host move" win "GitHub API rate limit exceeded (HTTP 429) on the repository runner list; the runner group list was not read"
[[ "$heavy" == '"pool-win-heavy"' && "$light" == '"pool-ubuntu-light"' ]] || fail "pool+light fallback: $(cat "$tmp/out")"
[[ "$reason" == *"; light on ubuntu: "*"; picked by status: "* ]] || fail "pool+light fallback reason: '$reason'"
reset
var win status-valid-win-accepting.json 10 'classes.heavy.slots=2' 'classes.heavy.busy=2' 'classes.heavy.queued=4'
var ubuntu status-valid-ubuntu-accepting.json 10 'repos=["example-app"]' 'classes.heavy.busy=0'
refuse group-runners 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 600))"
limited POOL_SPLIT_HEAVY=true POOL_SLOWDOWN=ubuntu=2.2 POOL_HEAVY_JOBS=4 POOL_PREFER=win
picked_by_status "primary limit + split-heavy" win "GitHub API rate limit exceeded (HTTP 403) on the runner group 42 list"
[[ "$heavy_runners" == '["win","win","ubuntu","ubuntu"]' ]] || fail "split-heavy fallback: $heavy_runners"
# Fast lane + runner-list rate limit: still warns and notes picked by status.
fake_date="Fri, 18 Dec 2026 12:00:00 GMT"
fast_reset
refuse repo-runners 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 3000000))"
limited "${marked[@]}"
picked_by_status "primary limit + fast lane marked" win "GitHub API rate limit exceeded (HTTP 403) on the repository runner list; the runner group list was not read"
[[ "$heavy" == '"pool-win-heavy-fast"' ]] || fail "fast lane fallback heavy: $heavy"
# Fast lane mark also rate-limited under the same exhausted quota: no wait, ordinary label, picked by status.
fast_reset
refuse repo-runners 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 3000000))"
refuse mark 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 3000000))"
limited "${marked[@]}"
picked_by_status "primary limit on runner list and fast lane mark" ubuntu "GitHub API rate limit exceeded (HTTP 403) on the repository runner list; the runner group list was not read"
[[ "$heavy" == '"pool-ubuntu-heavy"' ]] || fail "fast lane mark also limited heavy: $heavy"
lane "primary limit on runner list and fast lane mark" "not read: GitHub API rate limit exceeded (HTTP 403)"
slept_for "primary limit on runner list and fast lane mark" ""
fake_date="Wed, 18 Nov 2026 03:00:00 GMT"
# Status changes during an earlier wait are re-read before deciding whether to fall back.
reset
answer var-ubuntu
var ubuntu status-valid-ubuntu-draining.json 10 'repos=["example-app"]'
refuse repo-runners 429 "$secondary" "retry-after: 200"
refuse group-runners 429 "$secondary" "retry-after: 101"
limited
picked_by_status "ubuntu drains during wait before fallback" win "GitHub API rate limit exceeded (HTTP 429) on the runner group 42 list"
slept_for "ubuntu drains during wait before fallback" 200
reset
answer var-win
answer var-ubuntu
var win status-valid-win-paused.json 10
var ubuntu status-valid-ubuntu-draining.json 10 'repos=["example-app"]'
refuse repo-runners 429 "$secondary" "retry-after: 200"
refuse group-runners 429 "$secondary" "retry-after: 101"
limited
refused "both hosts stop accepting during wait before fallback" "cannot pick by status (win: paused; ubuntu: draining)"
slept_for "both hosts stop accepting during wait before fallback" 200
reset
answer var-win
refuse var-win 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 3000))"
refuse repo-runners 429 "$secondary" "retry-after: 200"
refuse group-runners 429 "$secondary" "retry-after: 101"
limited
refused "status re-read hits rate limit before fallback" "status unreadable: win GitHub API rate limit exceeded (HTTP 403)"
slept_for "status re-read hits rate limit before fallback" 200
# Rule 4 after a wait: the list is read, and what it holds still fails the step.
reset
runners repo-runners 1 "self-hosted pool-win-heavy prod"
refuse repo-runners 429 "$secondary" "retry-after: 60"
limited
refused "a production runner behind a limit" "1 runner(s) in the repository runner list carry a pool label and a prod label"
slept_for "a production runner behind a limit" 60
reset
refuse repo-runners 429 "$secondary" "retry-after: 60"
refuse repo-runners 403 "$forbidden" "x-ratelimit-remaining: 4321"
limited
refused "a missing permission after a wait" "the repository runner list unreadable: request failed (HTTP 403)"
slept_for "a missing permission after a wait" 60
# A status read before a wait is read again: ubuntu had room, then drains.
reset
answer var-ubuntu
var ubuntu status-valid-ubuntu-draining.json 10 'repos=["example-app"]'
refuse repo-runners 429 "$secondary" "retry-after: 200"
limited
want "ubuntu drains during the wait" win
slept_for "ubuntu drains during the wait" 200
asked "ubuntu drains during the wait" /POOL_STATUS_UBUNTU 2
asked "ubuntu drains during the wait" /POOL_STATUS_WIN 2
asked "ubuntu drains during the wait" /example-app/actions/runners 2
# Only a status older than the wait is read again.
reset
refuse var-win 429 "$secondary" "retry-after: 60"
limited
want "a wait before the first status" ubuntu
[[ "$calls" == 5 ]] || fail "a wait before the first status: $calls requests, want 5"
reset
answer var-win
refuse var-win 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 3000))"
refuse group-runners 429 "$secondary" "retry-after: 60"
limited
refused "the limit is back when the status is read again" "status unreadable: win GitHub API rate limit exceeded (HTTP 403)"
slept_for "the limit is back when the status is read again" 60
# So is a runner list. Page 1 holds 100 of 101 runners, the last a production one.
# During the wait before page 2 a runner goes and that one moves to page 1.
clean=()
for _ in $(seq 100); do clean+=("self-hosted pool-win-heavy"); done
for route in repo-runners:"the repository runner list" group-runners:"the runner group 42 list"; do
  list="${route%%:*}"
  what="${route#*:}"
  unread=""
  if [[ "$list" == repo-runners ]]; then unread="; the runner group list was not read"; fi
  reset
  runners "$list" 101 "${clean[@]}"
  answer "$list"
  refuse "$list.p2" 429 "$secondary" "retry-after: 60"
  runners "$list" 100 "${clean[@]:0:99}" "self-hosted pool-ubuntu-heavy prod"
  runners "$list.p2" 100
  limited
  refused "$list: a production runner moves to page 1 during a wait" "1 runner(s) in $what carry a pool label and a prod label"
  slept_for "$list: a production runner moves to page 1 during a wait" 60
  # The same wait, nothing moves: both pages are read again from page 1.
  reset
  runners "$list" 101 "${clean[@]}"
  runners "$list.p2" 101 "self-hosted pool-ubuntu-heavy"
  refuse "$list.p2" 429 "$secondary" "retry-after: 60"
  limited
  want "$list: 101 runners, a wait before page 2" ubuntu
  slept_for "$list: 101 runners, a wait before page 2" 60
  # Read again, it must still be complete, and its waits come from the same 300 seconds.
  reset
  runners "$list" 101 "${clean[@]}"
  runners "$list.p2" 101
  refuse "$list.p2" 429 "$secondary" "retry-after: 60"
  limited
  refused "$list: incomplete when read again" "$what unreadable: incomplete (100 of 101 runners)"
  reset
  runners "$list" 101 "${clean[@]}"
  runners "$list.p2" 101 "self-hosted pool-ubuntu-heavy"
  answer "$list"
  refuse "$list" 429 "$secondary" "retry-after: 101"
  refuse "$list.p2" 429 "$secondary" "retry-after: 200"
  limited
  picked_by_status "$list: limited again when read again, fresh accepting" ubuntu "GitHub API rate limit exceeded (HTTP 429) on $what$unread"
  slept_for "$list: limited again when read again, fresh accepting" 200
  reset
  stale_hosts
  runners "$list" 101 "${clean[@]}"
  runners "$list.p2" 101 "self-hosted pool-ubuntu-heavy"
  answer "$list"
  refuse "$list" 429 "$secondary" "retry-after: 101"
  refuse "$list.p2" 429 "$secondary" "retry-after: 200"
  limited
  refused "$list: limited again when read again, stale status" "$what unreadable: GitHub API rate limit exceeded (HTTP 429)"
  slept_for "$list: limited again when read again, stale status" 200
  # Page 1 clean, page 2 hits an unwaitable rate limit: fresh accepting status picks by status.
  reset
  runners "$list" 101 "${clean[@]}"
  refuse "$list.p2" 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 600))"
  limited
  picked_by_status "$list: page 2 rate-limited, page 1 clean" ubuntu "GitHub API rate limit exceeded (HTTP 403) on $what$unread"
  slept_for "$list: page 2 rate-limited, page 1 clean" ""
  # Page 1 already contains a production runner, page 2 hits a rate limit: never falls back past it.
  reset
  runners "$list" 101 "${clean[@]:0:99}" "self-hosted pool-ubuntu-heavy prod"
  refuse "$list.p2" 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 600))"
  limited
  refused "$list: page 2 rate-limited after prod runner on page 1" "1 runner(s) in $what carry a pool label and a prod label"
  slept_for "$list: page 2 rate-limited after prod runner on page 1" ""
  # Page 1 has a runner without labels (100 entries so page 2 is fetched), page 2 hits a rate limit: fails closed.
  reset
  python3 -I - "$tmp/$list.body" <<'PY'
import json, sys
runners = [{"id": i, "name": f"runner-{i}", "labels": [{"name": "pool-win-heavy"}]} for i in range(99)]
runners.append({"id": 99, "name": "x"})
json.dump({"total_count": 101, "runners": runners}, open(sys.argv[1], "w", encoding="utf-8"))
PY
  refuse "$list.p2" 403 "$used_up" "x-ratelimit-remaining: 0" "x-ratelimit-reset: $((now + 600))"
  limited
  refused "$list: page 2 rate-limited after malformed page 1" "$what unreadable: a runner without labels"
  slept_for "$list: page 2 rate-limited after malformed page 1" ""
  # Paginated wait-and-restart: post-wait page 2 sees a production runner, then restarted page 1 hits an unwaitable limit.
  reset
  runners "$list" 101 "${clean[@]}"
  runners "$list.p2" 101 "self-hosted pool-ubuntu-heavy prod"
  answer "$list"
  refuse "$list" 429 "$secondary" "retry-after: 101"
  refuse "$list.p2" 429 "$secondary" "retry-after: 200"
  limited
  refused "$list: post-wait page 2 prod runner preserved when restart hits limit" "1 runner(s) in $what carry a pool label and a prod label"
  slept_for "$list: post-wait page 2 prod runner preserved when restart hits limit" 200
  # Paginated wait-and-restart: post-wait page 2 sees a production runner, restarted page 1 is clean, round-2 page 2 hits limit.
  reset
  runners "$list" 101 "${clean[@]}"
  runners "$list.p2" 101 "self-hosted pool-ubuntu-heavy prod"
  refuse "$list.p2" 429 "$secondary" "retry-after: 200"
  answer "$list.p2"
  refuse "$list.p2" 429 "$secondary" "retry-after: 101"
  limited
  refused "$list: post-wait page 2 prod runner preserved when round-2 page 2 hits limit" "1 runner(s) in $what carry a pool label and a prod label"
  slept_for "$list: post-wait page 2 prod runner preserved when round-2 page 2 hits limit" 200
  # Paginated wait-and-restart: page 1 has a prod runner, page 2 waits cleanly, restarted page 1 hits unwaitable limit.
  reset
  runners "$list" 101 "${clean[@]:0:99}" "self-hosted pool-ubuntu-heavy prod"
  runners "$list.p2" 101 "self-hosted pool-ubuntu-heavy"
  answer "$list"
  refuse "$list" 429 "$secondary" "retry-after: 101"
  refuse "$list.p2" 429 "$secondary" "retry-after: 200"
  limited
  refused "$list: page 1 prod runner preserved across wait-and-restart limit" "1 runner(s) in $what carry a pool label and a prod label"
  slept_for "$list: page 1 prod runner preserved across wait-and-restart limit" 200
  mv "$tmp/$list.p2.body" "$tmp/unused.body"
done
# A wait after a list was read makes that list old too: for the other list ...
reset
answer repo-runners
runners repo-runners 1 "self-hosted pool-win-heavy prod"
refuse group-runners 429 "$secondary" "retry-after: 60"
limited
refused "a production runner appears while the group list waits" "1 runner(s) in the repository runner list carry a pool label and a prod label"
slept_for "a production runner appears while the group list waits" 60
# ... and for a status that is read again.
reset
answer var-win
refuse var-win 429 "$secondary" "retry-after: 30"
refuse group-runners 429 "$secondary" "retry-after: 60"
answer group-runners
runners group-runners 1 "self-hosted pool-ubuntu-heavy prod"
limited
refused "a production runner appears while a status waits" "1 runner(s) in the runner group 42 list carry a pool label and a prod label"
slept_for "a production runner appears while a status waits" "60 30"
# A wait of the last request: that one is new, the rest is read again once.
reset
refuse group-runners 429 "$secondary" "retry-after: 60"
limited
want "the group list waits" ubuntu
[[ "$calls" == 8 ]] || fail "the group list waits: $calls requests, want 8: $(cat "$tmp/urls")"
asked "the group list waits" /runner-groups/42/runners 2
asked "the group list waits" /example-app/actions/runners 2
# The fast lane's mark is optional: no wait, no mark, the ordinary pick.
fake_date="Fri, 18 Dec 2026 12:00:00 GMT"
fast_reset
refuse mark 429 "$secondary" "retry-after: 10"
limited "${marked[@]}"
plain "the mark read is limited" ubuntu
lane "the mark read is limited" "not read: GitHub API rate limit exceeded (HTTP 429)"
slept_for "the mark read is limited" ""
[[ "$calls" == 5 ]] || fail "a pick with a fast lane host makes $calls requests, want 5"
fake_date="Wed, 18 Nov 2026 03:00:00 GMT"
# The requests of an ordinary pick: a status per host and the two runner lists.
reset
pick
[[ "$calls" == 4 ]] || fail "an ordinary pick makes $calls requests, want 4"
pick POOL_MODE=ubuntu
[[ "$calls" == 3 ]] || fail "a fixed host makes $calls requests, want 3"

echo "pool-pick: $cases cases passed (rules 1-9, split-heavy, bounded overflow, rate limit, fixtures, token handling, outputs)"
