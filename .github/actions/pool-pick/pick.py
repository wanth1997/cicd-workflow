#!/usr/bin/env python3
"""pool-pick: choose which self-hosted pool host the jobs of a workflow run
go to. Run by action.yml; every input comes from the environment (see
README.md for the inputs). A run is picked, queues, or fails the step: no
outcome is a GitHub-hosted runner.

Rules, in order:

1. An untrusted run fails the step: a pull_request* run whose head repo is
   not this repository, a workflow_run run whose triggering run's head repo
   is not this repository or whose repository is not private (internal is not
   enough), the event pull_request_target, an actor or triggering actor
   dependabot[bot], a public repository (or one whose visibility is unknown).
2. Mode github was removed: it fails the step, as an unknown mode does,
   before rule 1. The inputs github-heavy, github-light and max-backlog are
   ignored, whatever they hold, with one warning each before any input is
   checked.
3. A status that cannot be read fails the step, fixed modes included: no
   token, a failed request, JSON it cannot read, a `v` it does not know.
   A request of rule 3 or 4 that GitHub refuses for its rate limit is first
   waited for ("Rate limit" below). A status that still cannot be read fails
   the step and names the rate limit.
4. A runner of this repository or of its runner group (runner-group-id)
   with a pool-* label and a label containing "prod" fails the step, and so
   does a runner list it cannot read in full. Without a valid
   runner-group-id (a positive integer) the group cannot be checked, so the
   step fails before any lookup. Exception: when a runner list still cannot
   be read because of a confirmed GitHub rate limit (HTTP 429, a numeric
   retry-after, or a message naming a rate limit — not a 403 permission
   error carrying x-ratelimit-remaining: 0 alone) and at least one host
   status that can be picked is fresh, accepting, lists this repository and
   has slots for every class (rules 5-6), pool-pick picks by that status
   instead of failing, and logs in one line that it picked by status and
   why. If the repository runner list hits that limit before the runner
   group list is read, pool-pick makes no further request to the runner
   group list and says in the warning that the runner group list was not
   read. Any other failure (missing permission, bad token, stale or missing
   status, no accepting host, or a production runner already seen) still
   fails the step. Because statuses and runner lists use the same token, a
   quota already used up before the pick (or during a post-wait status
   re-read) still fails at the status read after its bounded wait.
5. Candidates: a fresh status (updated at most 120 seconds ago by the
   GitHub clock), state accepting, this repository in `repos`, a slot for
   every class the workflow uses.
6. auto: the candidate with the most free slots of the main class
   (heavy when used), a tie goes to `prefer`. With fill prefer, `prefer`
   takes the run whenever it is a candidate with a free main-class slot;
   otherwise the most free slots, as with fill spread. When every candidate
   is full the run queues on the one with the smallest backlog (a tie goes
   to `prefer`). No candidate: rule 7. An unknown fill fails the step.
   With slowdown set, fill is not used: each candidate's finish is
   ceil((busy + queued + heavy-jobs) / slots) x its factor (main class), the
   smallest finish takes the run (a tie goes to `prefer`). A valid host id
   in slowdown that is not in hosts is ignored with a warning.
   With split-heavy true (heavy in classes, heavy-jobs > 1), each heavy job
   is assigned greedily to the candidate with the smallest single-job finish
   ceil((busy + queued + assigned + 1) / slots) x factor (a tie goes to
   `prefer`; without slowdown and with fill prefer, `prefer`'s free slots
   fill first). In auto and pool heavy picks when `prefer` is a candidate,
   optional non-negative integers (0 allowed, empty unlimited) cap overflow
   off `prefer`: max-overflow-per-run limits how many heavy jobs in this run
   may go to non-prefer hosts, and max-overflow-ahead limits how many queued
   heavy jobs may be waiting ahead on a non-prefer host before placement
   (max(0, busy + queued + assigned - slots) <= N; running jobs on slots do
   not count). Under split-heavy, remaining jobs stay on `prefer`; for an
   indivisible whole-run or single-job heavy pick, any non-prefer host that
   cannot take the run within both limits is excluded and the run stays on
   `prefer` if none qualify. Both caps are disabled when `prefer` is
   unavailable. Outputs runs_on_heavy_jobs and heavy_runners list the
   per-job assignments ordered fastest host first (factor, prefer, hosts);
   runner is the host with the most heavy jobs (tie to prefer, then hosts),
   and runs_on_heavy is runs_on_heavy_jobs[0].
7. Waiting. A host can serve the run when it lists this repository and has a
   slot of every class but heavy (0 heavy slots: an xl job borrows them).
   auto and pool (the same since github went) with no candidate: the jobs
   wait, with a warning, on `prefer` when it can serve the run, else on the
   first of `hosts` that can. A
   host id is fixed: a stale or not accepting host is still picked, with a
   warning. No host that can serve the run: the jobs would never start, so
   the step fails, with each host's reason.
8. Fast lane: only when a host that rule 6 or 7 may read is fresh and
   accepting, lists this repository, has a slot of every class but heavy
   (0 heavy slots: an xl job borrows them), and has a valid `fast`, the
   variable POOL_FAST_LANE of the status repo is read (pool/docs/status.md
   "Fast lane"). A run whose repository and branch are the mark's goes to
   such a host, also when its heavy slots are full, ahead of split-heavy,
   slowdown and fill: every heavy job gets that status's `fast.label`; light
   follows rule 9. A missing,
   unreadable, malformed, not yet begun or ended mark, or a failed read, is
   no mark: the pick of rules 6 and 7, unchanged.
9. Light host: a run that uses heavy and light, and mode not a host id; n is light-jobs (1 when empty). The light jobs
   stay on heavy's host while it is fresh, accepting and has at least n
   free light slots. The other hosts that may take them are fresh,
   accepting, list this repository and have light slots (heavy slots are
   not needed). With fewer than n but more than 0 free there, they go to
   such a host with more free light slots than heavy's host, the most free
   first (a tie goes to `prefer`, then the hosts order); else they stay.
   With none free there (or heavy's host not fresh and accepting), they go
   to such a host with a free light slot, the most free first, the same
   tie-break; else to such a host with a smaller light backlog than heavy's
   host, the smallest first (any such host when heavy waits on a stale or
   not accepting host, rule 7); else they stay. With n = 1 the middle
   case never arises. fill and slowdown are not used.
   `runner` stays heavy's host; the reason, and so the pick line, ends with
   "; light on <host>: ..." when light moves, and nothing changes when it
   stays.

Rate limit. A 403 or 429 answer is a rate limit when x-ratelimit-remaining
is 0, retry-after is a number of seconds, the status is 429, or the answer's
message names a rate limit; any other 403 (a missing permission) fails at
once. The wait is until x-ratelimit-reset (remaining 0) or for retry-after,
the longer when both apply, and at least 5 seconds, doubled with each further
refusal of the same request, so repeats are never a tight loop. The request
is then sent again, after one notice. All waits of one pick add up to at most
MAX_WAIT_SECONDS: that minimum is cut to what is left, and a limit that ends
later is not waited for. Without a usable header there is no wait. A status
or a runner list read before a wait, a list with a wait between two of its
pages too, is read again after it, a list from page 1, so rules 4 and 5
never judge an old one. When a runner list still cannot be read because of a
confirmed rate limit (HTTP 429, a numeric retry-after, or a message naming
a rate limit), statuses older than the last wait are read again; if a host
that may be picked has a fresh, accepting status with the needed slots,
pool-pick picks by that status (with a warning annotation that says in one
line it picked by status and why, and notes when the runner group list was
not read). Otherwise — including when a status itself cannot be read, a 403
answer does not itself confirm a rate limit, or every host is stale or not
accepting — the step fails and says when the limit ends, by GitHub's headers
only: when they say it is over already, it says that the end is unknown. The
fast lane's mark (rule 8) is never waited for: a limit there is a failed
read, no mark.

The token reaches curl on stdin only (`--header @-`); neither the token, the
responses nor their headers are printed. It is removed from the environment
of every process this script starts.
"""
import datetime
import decimal
import email.utils
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

STALE_SECONDS = 120
CLASSES = ("heavy", "light")
# A host id is checked by format only: POOL_HOSTS names the hosts that exist,
# so a new or renamed host needs no change here. Uppercase is refused.
HOST_RE = re.compile(r"^[a-z][a-z0-9]*$")
# The modes that are not a host; github was one and stays reserved.
RESERVED_IDS = ("auto", "pool", "github")
REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
STATES = ("accepting", "paused", "held", "draining")
FILLS = ("spread", "prefer")
SLOWDOWN_MIN, SLOWDOWN_MAX = decimal.Decimal(1), decimal.Decimal(10)
FACTOR_RE = re.compile(r"^[0-9]{1,2}(?:\.[0-9]{1,2})?$")
TRUSTED_VISIBILITY = ("private", "internal")
# Inputs of the removed GitHub-hosted pick: accepted, never read, warned about.
IGNORED_INPUTS = (
    ("github-heavy", "POOL_GITHUB_HEAVY", "no job goes to a GitHub-hosted runner"),
    ("github-light", "POOL_GITHUB_LIGHT", "no job goes to a GitHub-hosted runner"),
    ("max-backlog", "POOL_MAX_BACKLOG", "a full pool always queues"),
)
# The fast lane's mark (fast-lane-v1.schema.json, copied in fixtures/) and the
# status field `fast` (status-v1). Patterns are matched whole, as JSON Schema's.
FAST_VARIABLE = "POOL_FAST_LANE"
FAST_MAX_SECONDS = 86400        # until at most 24 hours after since
FAST_SKEW_SECONDS = 300         # a since this far ahead of the pick's clock still counts
MARK_FIELDS = {
    "repo": re.compile(r"[A-Za-z0-9]([A-Za-z0-9-]{0,25}[A-Za-z0-9])?"),
    "branch": re.compile(r"[A-Za-z0-9._/-]{1,200}"),
    "since": re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"),
    "until": re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"),
    "said": re.compile(r"[^\n\r]+"),
}
MARK_SAID_MAX = 200
FAST_LABEL_RE = re.compile(r"pool-[a-z0-9]+-heavy-fast")
PER_PAGE = 100
MAX_PAGES = 5
# Rate limit waits of one pick, added up. The pick holds a light slot while it
# sleeps, so it sits out a secondary limit (usually about a minute) or the end
# of the hourly window, not a whole hour.
MAX_WAIT_SECONDS = 300
MIN_WAIT_SECONDS = 5            # a request's first wait at least; doubles with each further one
RESET_SKEW_SECONDS = 60         # a reset further in the past than this is not usable


class InputError(Exception):
    pass


class Unreadable(Exception):
    pass


class RateLimited(Unreadable):
    """GitHub's rate limit refused the request. seconds: until it ends, by the
    answer's headers, or None when they do not say; now: the answer's time;
    confirmed: the answer itself names a limit (HTTP 429, numeric retry-after,
    or a message naming a rate limit), not x-ratelimit-remaining: 0 alone."""

    def __init__(self, status, seconds, now, confirmed=True):
        super().__init__(f"GitHub API rate limit exceeded (HTTP {status})")
        self.seconds = seconds
        self.now = now
        self.confirmed = confirmed

    def after(self, seconds):
        return (self.now + datetime.timedelta(seconds=seconds)).strftime("%Y-%m-%d %H:%M:%S UTC")


class RateLimitExhausted(Unreadable):
    """A confirmed rate limit could not be waited out (unknown end or beyond MAX_WAIT_SECONDS)."""

    def __init__(self, message, summary):
        super().__init__(message)
        self.summary = summary


class Refused(Exception):
    """No pool host may or can take the run: the step fails with this reason."""

    def __init__(self, reason, hosts=()):
        super().__init__(reason)
        self.hosts = list(hosts)   # the hosts read so far, for the detail lines


def env(name, default=""):
    return os.environ.get(name, default).strip()


def one_line(text, limit=300):
    """Printable, single line, bounded: safe in outputs, annotations and logs."""
    text = re.sub(r"[\x00-\x1f\x7f]+", " ", str(text)).strip()
    return text if len(text) <= limit else text[: limit - 3] + "..."


def is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


# --- inputs --------------------------------------------------------------

def split_list(text):
    return [item.strip() for item in text.split(",") if item.strip()]


def read_slowdown(text, hosts):
    """slowdown: '' -> (None, []), else ({host: Decimal factor} or None, [warning, ...])."""
    if not text:
        return None, []
    usage = ("slowdown must be empty or <host>=<factor>[,<host>=<factor>...] with each host a "
             "distinct valid host id (not auto, pool or github) and each factor a decimal from "
             "1.0 to 10.0 (at most two decimal places)")
    seen = set()
    factors = {}
    warnings = []
    for item in text.split(","):
        host, sep, factor = (part.strip() for part in item.partition("="))
        if (not sep or not HOST_RE.match(host) or host in RESERVED_IDS
                or host in seen or not FACTOR_RE.match(factor)):
            raise InputError(usage)
        value = decimal.Decimal(factor)
        if not SLOWDOWN_MIN <= value <= SLOWDOWN_MAX:
            raise InputError(usage)
        seen.add(host)
        if host not in hosts:
            warnings.append(f"slowdown host {host} is not in hosts ({', '.join(hosts)}); ignoring")
        else:
            factors[host] = value
    if not factors:
        return None, warnings
    return {h: factors.get(h, decimal.Decimal("1.0")) for h in hosts}, warnings


def deprecated_warnings():
    """One warning for each deprecated input that is set; it never holds the value."""
    return [f"{name} is ignored and will be removed: {why}; delete the input"
            for name, variable, why in IGNORED_INPUTS if env(variable)]


def read_inputs():
    raw_mode = env("POOL_MODE") or "auto"
    hosts = split_list(env("POOL_HOSTS") or "win,ubuntu")
    if not hosts or len(set(hosts)) != len(hosts) or not all(HOST_RE.match(h) for h in hosts):
        raise InputError("hosts must be a comma-separated list of distinct host ids, each lowercase letters "
                         "and digits starting with a letter (win, ubuntu, ubuntu2, ...)")
    if any(h in RESERVED_IDS for h in hosts):
        raise InputError("hosts must not use auto, pool or github as a host id "
                         "(they are reserved)")
    if raw_mode == "github":
        raise InputError("mode github was removed: pool-pick never picks a GitHub-hosted runner "
                         "(use auto, pool or a host id, or delete the variable for auto)")
    if raw_mode not in RESERVED_IDS and raw_mode not in hosts:
        raise InputError(f"mode must be unset, auto, pool or one of {', '.join(hosts)} "
                         "(delete the variable for auto)")
    classes = split_list(env("POOL_CLASSES") or "heavy,light")
    if not classes or len(set(classes)) != len(classes) or not set(classes) <= set(CLASSES):
        raise InputError("classes must be heavy, light or heavy,light")
    prefer = env("POOL_PREFER") or ("ubuntu" if "ubuntu" in hosts else hosts[0])
    if prefer not in hosts:
        raise InputError(f"prefer must be one of {', '.join(hosts)}")
    fill = env("POOL_FILL") or "spread"
    if fill not in FILLS:
        raise InputError("fill must be unset, spread or prefer")
    slowdown, warnings = read_slowdown(env("POOL_SLOWDOWN"), hosts)
    heavy_jobs = env("POOL_HEAVY_JOBS") or "1"
    if not re.fullmatch(r"[1-9][0-9]{0,5}", heavy_jobs):
        raise InputError("heavy-jobs must be empty or a positive integer")
    raw_split = os.environ.get("POOL_SPLIT_HEAVY", "")
    if raw_split not in ("", "false", "true"):
        raise InputError("split-heavy must be empty, true or false")
    raw_max_overflow_per_run = os.environ.get("POOL_MAX_OVERFLOW_PER_RUN", "")
    if raw_max_overflow_per_run and not re.fullmatch(r"0|[1-9][0-9]{0,5}", raw_max_overflow_per_run):
        raise InputError("max-overflow-per-run must be empty or a non-negative integer")
    raw_max_overflow_ahead = os.environ.get("POOL_MAX_OVERFLOW_AHEAD", "")
    if raw_max_overflow_ahead and not re.fullmatch(r"0|[1-9][0-9]{0,5}", raw_max_overflow_ahead):
        raise InputError("max-overflow-ahead must be empty or a non-negative integer")
    light_jobs = env("POOL_LIGHT_JOBS") or "1"
    if not re.fullmatch(r"[1-9][0-9]{0,5}", light_jobs):
        raise InputError("light-jobs must be empty or a positive integer")
    group = env("POOL_RUNNER_GROUP_ID")
    status_repo = env("POOL_STATUS_REPO")
    if not REPO_RE.match(status_repo):
        raise InputError("status-repo must be owner/name")
    repository = env("GITHUB_REPOSITORY")
    if not REPO_RE.match(repository):
        raise InputError("GITHUB_REPOSITORY is not owner/name")
    return {
        "mode": raw_mode,
        "hosts": hosts,
        "classes": classes,
        "main": "heavy" if "heavy" in classes else classes[0],
        "prefer": prefer,
        "fill": fill,
        "slowdown": slowdown,
        "warnings": warnings,
        "heavy_jobs": int(heavy_jobs),
        "split_heavy": raw_split == "true",
        "max_overflow_per_run": int(raw_max_overflow_per_run) if raw_max_overflow_per_run else None,
        "max_overflow_ahead": int(raw_max_overflow_ahead) if raw_max_overflow_ahead else None,
        "light_jobs": int(light_jobs),
        "group": group,
        "status_repo": status_repo,
        "repository": repository,
    }


# --- rule 1 --------------------------------------------------------------

def untrusted_reason(cfg):
    event = env("GITHUB_EVENT_NAME")
    if event == "pull_request_target":
        return f"untrusted run: event {event}"
    if event == "workflow_run":
        head = env("POOL_WORKFLOW_RUN_HEAD_REPO")
        if head.lower() != cfg["repository"].lower():
            return ("untrusted run: event workflow_run, the triggering run's head repo "
                    f"({one_line(head, 100) or 'unknown'}) is another repository")
    if event.startswith("pull_request"):
        head = env("POOL_PR_HEAD_REPO")
        if head.lower() != cfg["repository"].lower():
            return f"untrusted run: the pull request head repo ({one_line(head, 100) or 'unknown'}) is another repository"
    for name in ("GITHUB_ACTOR", "GITHUB_TRIGGERING_ACTOR"):
        if env(name) == "dependabot[bot]":
            return "untrusted run: a Dependabot run"
    visibility = env("POOL_REPO_VISIBILITY").lower()
    if visibility not in TRUSTED_VISIBILITY:
        if visibility == "public":
            return "untrusted run: the repository is public"
        return "untrusted run: the repository visibility is unknown (treated as public)"
    if event == "workflow_run" and visibility != "private":
        return f"untrusted run: event workflow_run in a repository that is {visibility}, not private"
    return None


# --- GitHub reads ----------------------------------------------------------

class Client:
    def __init__(self, token):
        self.token = token
        self.base = (env("GITHUB_API_URL") or "https://api.github.com").rstrip("/")
        self.tmp = tempfile.mkdtemp(prefix="pool-pick.", dir=env("RUNNER_TEMP") or None)
        self.env = {k: v for k, v in os.environ.items() if k != "POOL_PICK_TOKEN"}
        self.waited = 0   # seconds of rate limit waits so far; grows with every wait

    def get(self, path, wait=True):
        """GET path -> (parsed JSON, GitHub's Date or None). Raises Unreadable.

        A rate limit is waited out within the pick's budget, unless wait is false."""
        minimum = MIN_WAIT_SECONDS
        while True:
            try:
                return self.request(path)
            except RateLimited as exc:
                if not wait:
                    raise
                self.wait_out(exc, minimum)
                minimum *= 2

    def wait_out(self, limit, minimum):
        """Sleep until the rate limit ends, for minimum seconds at least while the
        budget lasts, or raise RateLimitExhausted (when confirmed) / Unreadable
        when the end is unknown or too late."""
        if limit.seconds is None:
            message = (f"{limit}, not a fault in the code: GitHub did not say when it ends; "
                       "re-run all jobs later")
            raise (RateLimitExhausted(message, str(limit)) if limit.confirmed else Unreadable(message)) from None
        left = MAX_WAIT_SECONDS - self.waited
        if left <= 0 or limit.seconds > left:
            # Only GitHub's own time is given as the end, never one from the minimum.
            end = (f"it ends at {limit.after(limit.seconds)}, re-run all jobs after that" if limit.seconds > 0 else
                   "cannot tell when it ends, by GitHub's headers it is over already; re-run all jobs later")
            message = (f"{limit}, not a fault in the code: {end} "
                       f"(a pick waits at most {MAX_WAIT_SECONDS}s in all, {self.waited}s used)")
            raise (RateLimitExhausted(message, str(limit)) if limit.confirmed else Unreadable(message)) from None
        seconds = max(limit.seconds, min(minimum, left))
        self.waited += seconds
        # Flushed: the log must say why the step stands still while it does.
        print(f"::notice title=pool-pick::{limit}: waiting {seconds}s, until {limit.after(seconds)}, then asking again "
              f"({self.waited}s of at most {MAX_WAIT_SECONDS}s in this pick)", flush=True)
        time.sleep(seconds)

    def request(self, path):
        """One GET, as get() without the waits. Raises RateLimited or another Unreadable."""
        body = os.path.join(self.tmp, "body")
        head = os.path.join(self.tmp, "head")
        for name in (body, head):
            if os.path.exists(name):
                os.remove(name)
        argv = ["curl", "--silent", "--header", "@-",
                "--header", "Accept: application/vnd.github+json",
                "--header", "X-GitHub-Api-Version: 2022-11-28",
                "--connect-timeout", "5", "--max-time", "20",
                "--dump-header", head, "--output", body, "--write-out", "%{http_code}",
                self.base + path]
        try:
            proc = subprocess.run(argv, input=f"Authorization: Bearer {self.token}\n",
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                  text=True, env=self.env, timeout=40)
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise Unreadable(f"request failed ({type(exc).__name__})") from None
        if proc.returncode != 0:
            raise Unreadable(f"request failed (curl exit {proc.returncode})")
        status = proc.stdout.strip()
        headers = response_headers(head)
        if status in ("403", "429"):
            limit = rate_limit(status, headers, body)
            if limit:
                raise limit
        if not re.fullmatch(r"2[0-9][0-9]", status):
            raise Unreadable(f"request failed (HTTP {one_line(status, 10) or 'no status'})")
        try:
            with open(body, encoding="utf-8") as f:
                data = json.load(f)
        except (OSError, ValueError, RecursionError):
            raise Unreadable("response is not json") from None
        return data, response_date(headers)


def response_headers(path):
    """The answer's headers by lowercase name; the last of a repeated one."""
    try:
        with open(path, encoding="latin-1") as f:
            lines = f.read().splitlines()
    except OSError:
        return {}
    pairs = (line.partition(":") for line in lines)
    return {name.strip().lower(): value.strip() for name, colon, value in pairs if colon}


def response_date(headers):
    try:
        when = email.utils.parsedate_to_datetime(headers["date"])
    except (KeyError, TypeError, ValueError):
        return None
    return when if when.tzinfo else when.replace(tzinfo=datetime.timezone.utc)


def rate_limit(status, headers, body):
    """The RateLimited of a 403 or 429 answer, or None when it is another refusal."""
    now = (response_date(headers) or datetime.datetime.now(datetime.timezone.utc)).astimezone(datetime.timezone.utc)
    retry_after, reset = (int(text) if re.fullmatch(r"[0-9]{1,10}", text) else None
                          for text in (headers.get("retry-after", ""), headers.get("x-ratelimit-reset", "")))
    used_up = headers.get("x-ratelimit-remaining") == "0"
    confirmed = status == "429" or retry_after is not None or names_rate_limit(body)
    if not (confirmed or used_up):
        return None
    ends = []   # seconds from now; None for a header that applies but cannot be used
    if "retry-after" in headers:
        ends.append(retry_after)
    if used_up:
        left = None if reset is None else reset - int(now.timestamp())
        ends.append(left if left is not None and left >= -RESET_SKEW_SECONDS else None)
    return RateLimited(status, None if not ends or None in ends else max(ends), now, confirmed)


def names_rate_limit(path):
    """Whether the refusal's message names a rate limit: a secondary one may have no header that does."""
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError, RecursionError):
        return False
    message = data.get("message") if isinstance(data, dict) else None
    return isinstance(message, str) and "rate limit" in message.lower()


def parse_time(text):
    if not isinstance(text, str):
        raise ValueError(text)
    when = datetime.datetime.fromisoformat(text.replace("Z", "+00:00"))
    if when.tzinfo is None:
        raise ValueError(text)
    return when


# --- rule 3: status --------------------------------------------------------

def check_status(doc, host):
    """The fields pool-pick uses, per status-v1; unknown fields are ignored."""
    if not isinstance(doc, dict):
        raise Unreadable(f"{host} status is not a JSON object")
    if not is_int(doc.get("v")) or doc["v"] != 1:
        raise Unreadable(f"{host} status has unknown version {one_line(json.dumps(doc.get('v')), 20)}")
    if doc.get("host") != host:
        raise Unreadable(f"{host} status names another host")
    if not is_int(doc.get("seq")) or doc["seq"] < 0:
        raise Unreadable(f"{host} status field seq is invalid")
    if doc.get("state") not in STATES:
        raise Unreadable(f"{host} status field state is invalid")
    repos = doc.get("repos")
    if not isinstance(repos, list) or not all(isinstance(r, str) for r in repos):
        raise Unreadable(f"{host} status field repos is invalid")
    classes = doc.get("classes")
    if not isinstance(classes, dict):
        raise Unreadable(f"{host} status field classes is invalid")
    for name in CLASSES:
        entry = classes.get(name)
        if not isinstance(entry, dict) or not all(
                is_int(entry.get(k)) and entry[k] >= 0 for k in ("slots", "busy", "queued")):
            raise Unreadable(f"{host} status field classes.{name} is invalid")
    if "reason" in doc and not isinstance(doc["reason"], str):
        raise Unreadable(f"{host} status field reason is invalid")


def read_host(client, cfg, host):
    path = f"/repos/{cfg['status_repo']}/actions/variables/POOL_STATUS_{host.upper()}"
    try:
        var, date = client.get(path)
    except Unreadable as exc:
        raise Unreadable(f"{host} {exc}") from None
    if not isinstance(var, dict) or not isinstance(var.get("value"), str):
        raise Unreadable(f"{host} variable has no value")
    try:
        updated = parse_time(var.get("updated_at"))
    except ValueError:
        raise Unreadable(f"{host} variable has no updated_at") from None
    try:
        doc = json.loads(var["value"])
    except (ValueError, RecursionError):
        raise Unreadable(f"{host} status is not json") from None
    check_status(doc, host)
    now = date or datetime.datetime.now(datetime.timezone.utc)
    age = max(0, int((now - updated).total_seconds()))
    name = cfg["repository"].split("/", 1)[1].lower()
    free = {c: doc["classes"][c]["slots"] - doc["classes"][c]["busy"] - doc["classes"][c]["queued"]
            for c in CLASSES}
    return {
        "host": host,
        "state": doc["state"],
        "age": age,
        "fresh": age <= STALE_SECONDS,
        "listed": name in (r.lower() for r in doc["repos"]),
        "slots": {c: doc["classes"][c]["slots"] for c in CLASSES},
        "free": free,
        "note": one_line(doc.get("reason", ""), 200),
        "fast": fast_label(doc, host),
        "waited": client.waited,   # the pick's rate limit waits before this read
    }


def read_hosts(client, cfg, known=()):
    """The status of every host the mode reads, in order. A host in known is kept
    unless the pick has waited for a rate limit since: it is then read again.
    It ends: another round takes another wait, and the waits are bounded."""
    names = [cfg["mode"]] if cfg["mode"] in cfg["hosts"] else cfg["hosts"]
    read = {h["host"]: h for h in known}
    while True:
        old = [n for n in names if n not in read or read[n]["waited"] != client.waited]
        if not old:
            return [read[n] for n in names]
        for name in old:
            read.pop(name, None)
            try:
                read[name] = read_host(client, cfg, name)
            except Unreadable as exc:
                raise Refused(f"status unreadable: {exc}", [read[n] for n in names if n in read]) from None


def fast_label(doc, host):
    """The label of status-v1's optional `fast` when it is valid and names this host's
    heavy fast label, else None: a host without it, or with one pick cannot use,
    never gets the fast label, and the rest of its status is read as before."""
    fast = doc.get("fast")
    if not isinstance(fast, dict):
        return None
    label = fast.get("label")
    if not (isinstance(label, str) and FAST_LABEL_RE.fullmatch(label) and label == f"pool-{host}-heavy-fast"):
        return None
    if not isinstance(fast.get("marked"), bool) or not all(
            is_int(fast.get(k)) and fast[k] >= 0 for k in ("busy", "queued")):
        return None
    return label


# --- rule 8: the fast lane's mark --------------------------------------------

def mark_time(text):
    return datetime.datetime.strptime(text, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)


def read_mark(text, now):
    """(mark, why) of POOL_FAST_LANE's value at now, as poolcfg.read_mark reads it.

    mark is the document when it is in force, else None and why says why
    (never with the words of `said`): unreadable (not JSON, v not 1, a
    required field missing or not matching the schema, until not after since
    or more than 24 hours after it), not begun (since more than 5 minutes
    ahead of now) or ended (now at or past until). Unknown fields are ignored."""
    try:
        doc = json.loads(text)
    except (ValueError, RecursionError):
        return None, "unreadable: not JSON"
    if not isinstance(doc, dict):
        return None, "unreadable: not a JSON object"
    v = doc.get("v")   # the schema's const 1: any JSON number equal to 1, never true
    if isinstance(v, bool) or not isinstance(v, (int, float)) or v != 1:
        return None, "unreadable: v is not 1"
    for name, pattern in MARK_FIELDS.items():
        value = doc.get(name)
        if not isinstance(value, str) or not pattern.fullmatch(value):
            return None, f"unreadable: {name} is missing or malformed"
    if len(doc["said"]) > MARK_SAID_MAX:
        return None, f"unreadable: said is longer than {MARK_SAID_MAX} characters"
    try:
        since, until = mark_time(doc["since"]), mark_time(doc["until"])
    except ValueError:
        return None, "unreadable: since or until is no time"
    if until <= since:
        return None, "unreadable: until is not after since"
    if (until - since).total_seconds() > FAST_MAX_SECONDS:
        return None, f"unreadable: until is more than {FAST_MAX_SECONDS // 3600} hours after since"
    if (since - now).total_seconds() > FAST_SKEW_SECONDS:
        return None, f"not begun: since {doc['since']}"
    if now >= until:
        return None, f"ended: until {doc['until']}"
    return doc, None


def fetch_mark(client, cfg):
    """(mark, why) from the status repo's POOL_FAST_LANE. Never raises: a failed read is no mark.
    A rate limit is not waited for either: the mark is optional, and the statuses would grow old."""
    try:
        var, date = client.get(f"/repos/{cfg['status_repo']}/actions/variables/{FAST_VARIABLE}", wait=False)
    except Unreadable as exc:
        if "(HTTP 404)" in str(exc):
            return None, "no mark"
        return None, f"not read: {exc}"
    if not isinstance(var, dict) or not isinstance(var.get("value"), str):
        return None, "not read: the variable has no value"
    return read_mark(var["value"], date or datetime.datetime.now(datetime.timezone.utc))


def run_branch():
    """The run's branch as pool-agent sees head_branch: the head branch of a pull request, else ref_name."""
    if env("GITHUB_EVENT_NAME").startswith("pull_request"):
        return env("GITHUB_HEAD_REF")
    return env("GITHUB_REF_NAME")


def fast_lane(client, cfg, hosts):
    """-> (host, label, note) when the fast lane takes the run, else (None, None, note);
    note is None when no host serves the fast label (the mark is then not read).

    Not eligible(): heavy slots 0 is an xl job borrowing them all (status-v1
    "Admission"), and a valid `fast` already says the host serves heavy jobs."""
    served = [h for h in hosts if h["fast"] and "heavy" in cfg["classes"] and h["listed"]
              and all(h["slots"][c] > 0 for c in cfg["classes"] if c != "heavy")
              and h["fresh"] and h["state"] == "accepting"]
    if not served:
        return None, None, None
    mark, why = fetch_mark(client, cfg)
    if mark is None:
        return None, None, why
    owner, _, name = cfg["repository"].partition("/")
    if owner.lower() != cfg["status_repo"].split("/", 1)[0].lower() or name != mark["repo"] \
            or run_branch() != mark["branch"]:
        return None, None, "the mark in force is for another repository or branch"
    best = order(served, lambda h: -h["free"]["heavy"], cfg)[0]
    return best, best["fast"], f"marked until {mark['until']}"


# --- rule 4: production labels ---------------------------------------------

def parse_runner_labels(runners, what):
    labelled = []
    for runner in runners:
        labels = runner.get("labels") if isinstance(runner, dict) else None
        if not isinstance(labels, list) or not all(
                isinstance(l, dict) and isinstance(l.get("name"), str) for l in labels):
            raise Unreadable(f"{what} unreadable: a runner without labels")
        labelled.append({l["name"].lower() for l in labels})
    return labelled


def prod_runner_hits(labelled):
    return sum(1 for labels in labelled
               if any(l.startswith("pool-") for l in labels) and any("prod" in l for l in labels))


def check_seen_runners(batches, what):
    """Fail closed if any already-read batch has a production runner or invalid entry."""
    for batch in batches:
        if not batch:
            continue
        hits = prod_runner_hits(parse_runner_labels(batch, what))
        if hits:
            raise Unreadable(f"{hits} runner(s) in {what} carry a pool label and a prod label")


def read_runners(client, path, what):
    """-> (the label set of every runner, client.waited at page 1). A rate limit
    wait before a later page starts the list again: a runner may have moved to a
    page already read. It ends, because the waits are bounded."""
    runners, seen, total, page, waited = [], [], None, 1, None
    while True:
        try:
            data, _ = client.get(f"{path}?per_page={PER_PAGE}&page={page}")
        except RateLimitExhausted as exc:
            # Never fall back past a production runner (or invalid entry) already seen on any page.
            check_seen_runners([runners, *reversed(seen)], what)
            raise RateLimitExhausted(f"{what} unreadable: {exc}", f"{exc.summary} on {what}") from None
        except Unreadable as exc:
            raise Unreadable(f"{what} unreadable: {exc}") from None
        if not isinstance(data, dict) or not is_int(data.get("total_count")) \
                or not isinstance(data.get("runners"), list):
            raise Unreadable(f"{what} unreadable: unexpected response")
        if page == 1:
            waited = client.waited
        elif client.waited != waited:
            if runners:
                seen.append(runners)
            if data["runners"]:
                seen.append(data["runners"])
            runners, page = [], 1
            continue
        total = data["total_count"]
        runners += data["runners"]
        if len(data["runners"]) < PER_PAGE or len(runners) >= total or page >= MAX_PAGES:
            break
        page += 1
    if len(runners) != total:
        raise Unreadable(f"{what} unreadable: incomplete ({len(runners)} of {total} runners)")
    return parse_runner_labels(runners, what), waited


def production_reason(client, cfg, passed):
    """Why a runner list fails rule 4, or None. passed holds client.waited at the
    read of each list that passed; one with no wait since is not read again."""
    org = cfg["repository"].split("/", 1)[0]
    repo_path = f"/repos/{cfg['repository']}/actions/runners"
    group_path = f"/orgs/{org}/actions/runner-groups/{cfg['group']}/runners"
    lists = [(repo_path, "the repository runner list"),
             (group_path, f"the runner group {cfg['group']} list")]
    for path, what in lists:
        if passed.get(path) == client.waited:
            continue
        try:
            runners, waited = read_runners(client, path, what)
        except RateLimitExhausted as exc:
            if path == repo_path and passed.get(group_path) != client.waited:
                raise RateLimitExhausted(
                    str(exc), f"{exc.summary}; the runner group list was not read"
                ) from None
            raise
        hits = prod_runner_hits(runners)
        if hits:
            return f"{hits} runner(s) in {what} carry a pool label and a prod label"
        passed[path] = waited
    return None


def read_checked_hosts(client, cfg):
    """-> (hosts, fallback): the status of every host the mode reads, after
    both runner lists passed rule 4 (fallback is None), or after a runner list
    hit a confirmed rate limit that could not be waited out and a fresh
    accepting host status lets the run proceed (fallback says which list and
    why). What was read before a rate limit wait is read again, until nothing
    is older than the last wait: each round more takes another wait, and the
    waits are bounded. Raises Refused."""
    hosts, passed = read_hosts(client, cfg), {}
    while True:
        try:
            prod = production_reason(client, cfg, passed)
        except RateLimitExhausted as exc:
            hosts = read_hosts(client, cfg, hosts)
            if candidates(cfg, hosts):
                return hosts, exc.summary
            raise Refused(f"{exc}; cannot pick by status ({describe(hosts, cfg)})", hosts) from None
        except Unreadable as exc:
            raise Refused(str(exc), hosts) from None
        if prod:
            raise Refused(prod, hosts)
        hosts = read_hosts(client, cfg, hosts)
        if all(waited == client.waited for waited in passed.values()):
            return hosts, None


# --- rules 5-7 -------------------------------------------------------------

def host_problems(h, cfg):
    problems = []
    if not h["listed"]:
        problems.append("repo not in repos")
    for c in cfg["classes"]:
        if h["slots"][c] <= 0:
            problems.append(f"no {c} slot")
    if not h["fresh"]:
        problems.append(f"offline (status {h['age']}s old)")
    if h["state"] != "accepting":
        problems.append(h["state"])
    return problems


def eligible(h, cfg):
    """Has slots for this repository's jobs now (rule 5): listed, with every class."""
    return h["listed"] and all(h["slots"][c] > 0 for c in cfg["classes"])


def candidates(cfg, hosts):
    """Rule 5 candidates: eligible, fresh, and accepting."""
    return [h for h in hosts if eligible(h, cfg) and h["fresh"] and h["state"] == "accepting"]


def serves(h, cfg):
    """Can ever run this repository's jobs. Heavy slots 0 is an xl job borrowing
    them all (status-v1 "Admission"), so heavy jobs wait there for their return."""
    return h["listed"] and all(h["slots"][c] > 0 for c in cfg["classes"] if c != "heavy")


def describe(hosts, cfg):
    return "; ".join(f"{h['host']}: {', '.join(host_problems(h, cfg)) or 'ok'}" for h in hosts)


def order(hosts, key, cfg):
    """Best first by key (smaller is better); a tie goes to prefer, then to the hosts order."""
    rank = {name: i for i, name in enumerate(cfg["hosts"])}
    return sorted(hosts, key=lambda h: (key(h), h["host"] != cfg["prefer"], rank[h["host"]]))


def show(number):
    """A Decimal with at least one decimal place and no trailing zeros past it: 11.0, 3.75."""
    text = f"{number:f}"
    if "." not in text:
        return text + ".0"
    text = text.rstrip("0")
    return text + "0" if text.endswith(".") else text


def finish(h, cfg):
    """Rounds of main-class slots until this run's jobs are done there, scaled by the host's factor."""
    main = cfg["main"]
    slots = h["slots"][main]
    ahead = slots - h["free"][main]   # busy + queued
    rounds = -(-(ahead + cfg["heavy_jobs"]) // slots)
    return rounds * cfg["slowdown"][h["host"]]


def slowdown_reason(cands, cfg):
    ranked = order(cands, lambda h: finish(h, cfg), cfg)
    parts = [f"{ranked[0]['host']} finish {show(finish(ranked[0], cfg))}"]
    for prev, h in zip(ranked, ranked[1:]):
        sign = "=" if finish(h, cfg) == finish(prev, cfg) else "<"
        parts.append(f"{sign} {h['host']} {show(finish(h, cfg))}")
    return ranked[0], " ".join(parts) + " (slowdown)"


def waiting_ahead(ahead_count, slot_count):
    """Queued jobs waiting ahead before placement (running jobs on slots do not count)."""
    return max(0, ahead_count - slot_count)


def overflow_allowed_cands(cands, cfg):
    """Filter accepting candidates for an indivisible heavy pick under overflow caps."""
    if "heavy" not in cfg["classes"]:
        return cands
    max_per_run = cfg["max_overflow_per_run"]
    max_ahead = cfg["max_overflow_ahead"]
    if max_per_run is None and max_ahead is None:
        return cands
    prefer_host = next((h for h in cands if h["host"] == cfg["prefer"]), None)
    if prefer_host is None:
        return cands
    if max_per_run is not None and cfg["heavy_jobs"] > max_per_run:
        return [prefer_host]
    if max_ahead is not None:
        return [
            h for h in cands
            if h["host"] == cfg["prefer"]
            or waiting_ahead(
                max(0, h["slots"]["heavy"] - h["free"]["heavy"]) + cfg["heavy_jobs"] - 1,
                h["slots"]["heavy"],
            ) <= max_ahead
        ]
    return cands


def choose_slowdown(cands, pick_cands, cfg):
    """Rule 6 with slowdown: the smallest finish."""
    best, reason = slowdown_reason(pick_cands, cfg)
    if len(pick_cands) < len(cands):
        sd_best, sd_reason = slowdown_reason(cands, cfg)
        if sd_best["host"] == best["host"]:
            reason = sd_reason
        else:
            reason = reason[:-len(" (slowdown)")] + " (slowdown, overflow capped)"
    return best, reason


def choose_split(cands, cfg):
    """Rule 6 with split-heavy: greedy expected-finish assignment per heavy job.
    -> (primary_host, heavy_runners, reason)."""
    main = "heavy"
    rank = {name: i for i, name in enumerate(cfg["hosts"])}
    factors = (cfg["slowdown"] if cfg["slowdown"] is not None
               else {h["host"]: decimal.Decimal("1.0") for h in cands})
    slots = {h["host"]: h["slots"][main] for h in cands}
    ahead = {h["host"]: max(0, h["slots"][main] - h["free"][main]) for h in cands}
    counts = {h["host"]: 0 for h in cands}
    prefer_host = next((h for h in cands if h["host"] == cfg["prefer"]), None)
    max_per_run = cfg["max_overflow_per_run"]
    max_ahead = cfg["max_overflow_ahead"]
    overflow_count = 0

    for _ in range(cfg["heavy_jobs"]):
        if prefer_host is not None and (max_per_run is not None or max_ahead is not None):
            if max_per_run is not None and overflow_count >= max_per_run:
                step_cands = [prefer_host]
            elif max_ahead is not None:
                step_cands = [
                    h for h in cands
                    if h["host"] == cfg["prefer"]
                    or waiting_ahead(ahead[h["host"]], slots[h["host"]]) <= max_ahead
                ]
            else:
                step_cands = cands
        else:
            step_cands = cands

        if (cfg["slowdown"] is None and cfg["fill"] == "prefer"
                and prefer_host is not None and ahead[prefer_host["host"]] < slots[prefer_host["host"]]):
            picked = prefer_host
        else:
            picked = order(
                step_cands,
                lambda h: -(-(ahead[h["host"]] + 1) // slots[h["host"]]) * factors[h["host"]],
                cfg,
            )[0]
        ahead[picked["host"]] += 1
        counts[picked["host"]] += 1
        if prefer_host is not None and picked["host"] != cfg["prefer"]:
            overflow_count += 1

    used = [h for h in cands if counts[h["host"]] > 0]
    used_ordered = sorted(used, key=lambda h: (factors[h["host"]], h["host"] != cfg["prefer"], rank[h["host"]]))
    primary = order(used, lambda h: -counts[h["host"]], cfg)[0]
    heavy_runners = [h["host"] for h in used_ordered for _ in range(counts[h["host"]])]

    if len(used_ordered) == 1:
        best = used_ordered[0]
        if cfg["slowdown"] is not None:
            sd_best, sd_reason = slowdown_reason(cands, cfg)
            if sd_best["host"] == best["host"]:
                reason = sd_reason
            else:
                reason = f"{best['host']} finish {show(finish(best, cfg))} (slowdown, overflow capped)"
        elif best["free"][main] > 0:
            suffix = " (fill prefer)" if (cfg["fill"] == "prefer" and best["host"] == cfg["prefer"]) else ""
            reason = f"{best['host']} has {best['free'][main]} free {main} slot(s){suffix}"
        else:
            waiting = -best["free"][main] + counts[best["host"]]
            if all(h["free"][main] <= 0 for h in cands):
                reason = f"pool full, queued on {best['host']} ({waiting} job(s) waiting, this run included)"
            else:
                reason = f"queued on {best['host']} ({waiting} job(s) waiting, this run included; overflow capped)"
    else:
        parts = []
        for h in used_ordered:
            name = h["host"]
            fin = -(-ahead[name] // slots[name]) * factors[name]
            parts.append(f"{counts[name]} {name} (finish {show(fin)})")
        suffix = (" (slowdown)" if cfg["slowdown"] is not None
                  else " (fill prefer)" if cfg["fill"] == "prefer" else "")
        reason = f"split {cfg['heavy_jobs']} heavy: {', '.join(parts)}{suffix}"

    return primary, heavy_runners, reason


def choose(cands, cfg):
    """-> (host, reason): one candidate for the whole run."""
    pick_cands = overflow_allowed_cands(cands, cfg)
    if cfg["slowdown"] is not None:
        return choose_slowdown(cands, pick_cands, cfg)
    main = cfg["main"]
    roomy = [h for h in pick_cands if h["free"][main] > 0]
    if cfg["fill"] == "prefer":
        first = [h for h in roomy if h["host"] == cfg["prefer"]]
        if first:
            return first[0], f"{first[0]['host']} has {first[0]['free'][main]} free {main} slot(s) (fill prefer)"
    if roomy:
        best = order(roomy, lambda h: -h["free"][main], cfg)[0]
        return best, f"{best['host']} has {best['free'][main]} free {main} slot(s)"
    best = order(pick_cands, lambda h: -h["free"][main], cfg)[0]
    if not all(h["free"][main] <= 0 for h in cands):
        capped_waiting = -best["free"][main] + cfg["heavy_jobs"]
        return best, f"queued on {best['host']} ({capped_waiting} job(s) waiting, this run included; overflow capped)"
    waiting = -best["free"][main] + 1   # jobs waiting for a slot there, this run included
    return best, f"pool full, queued on {best['host']} ({waiting} job(s) waiting, this run included)"


def decide(cfg, hosts):
    """-> (runner, reason, warn, split_runners) from readable host states. Raises Refused."""
    if cfg["mode"] in cfg["hosts"]:
        h = hosts[0]
        if not serves(h, cfg):
            raise Refused(f"pinned host {describe([h], cfg)}: the jobs would never start", hosts)
        problems = host_problems(h, cfg)
        if problems:
            return h["host"], f"pinned to {h['host']}, {', '.join(problems)}: the jobs wait for it", True, None
        return h["host"], f"pinned to {h['host']} ({h['free'][cfg['main']]} free {cfg['main']} slot(s))", False, None
    cands = candidates(cfg, hosts)
    if cands:
        if cfg["split_heavy"] and "heavy" in cfg["classes"] and cfg["heavy_jobs"] > 1:
            best, split_runners, reason = choose_split(cands, cfg)
            return best["host"], reason, False, split_runners
        best, reason = choose(cands, cfg)
        return best["host"], reason, False, None
    # Nothing can take the run now: it waits on prefer when that can serve it, else the first that can.
    usable = [h for h in hosts if serves(h, cfg)]
    if not usable:
        raise Refused(f"no pool host serves the run: {describe(hosts, cfg)}", hosts)
    best = order(usable, lambda h: 0, cfg)[0]
    return best["host"], (f"no pool host is accepting ({describe(hosts, cfg)}): "
                          f"waits on {best['host']}"), True, None


# --- rule 9 ----------------------------------------------------------------

def light_host(cfg, hosts, heavy):
    """-> (host id, why) when the light jobs leave heavy's host, else (None, None)."""
    if not {"heavy", "light"} <= set(cfg["classes"]) or cfg["mode"] in cfg["hosts"]:
        return None, None
    # heavy may wait on a host that is stale or not accepting (rule 7): its
    # light slots serve nobody, so any candidate beats it.
    ready = heavy["fresh"] and heavy["state"] == "accepting"
    jobs, here = cfg["light_jobs"], heavy["free"]["light"]
    if ready and here >= jobs:
        return None, None
    others = [h for h in hosts if h["host"] != heavy["host"] and h["listed"] and h["slots"]["light"] > 0
              and h["fresh"] and h["state"] == "accepting"]
    if ready and here > 0:
        # Some but not all of the run's light jobs fit here: move only for more room.
        more = [h for h in others if h["free"]["light"] > here]
        if not more:
            return None, None
        best = order(more, lambda h: -h["free"]["light"], cfg)[0]
        return best["host"], (f"light on {best['host']}: it has {best['free']['light']} free light slot(s), "
                              f"{here} on {heavy['host']} for {jobs} light jobs")
    there = (f"{heavy['host']} none" if ready
             else f"{heavy['host']} is {', '.join(host_problems(heavy, cfg))}")
    roomy = [h for h in others if h["free"]["light"] > 0]
    if roomy:
        best = order(roomy, lambda h: -h["free"]["light"], cfg)[0]
        return best["host"], f"light on {best['host']}: it has {best['free']['light']} free light slot(s), {there}"
    # Every light slot is taken: the smallest backlog, a tie to heavy's host.
    shorter = [h for h in others if not ready or h["free"]["light"] > heavy["free"]["light"]]
    if not shorter:
        return None, None
    best = order(shorter, lambda h: -h["free"]["light"], cfg)[0]
    there = f"{-heavy['free']['light'] + 1} on {heavy['host']}" if ready else there
    return best["host"], (f"light on {best['host']}: light slots full, queued on {best['host']} "
                           f"({-best['free']['light'] + 1} job(s) waiting, this run included; {there})")


def pick(cfg):
    """-> (runner, reason, warn, details, lane, light, split_runners): lane is the
    fast lane's (label, note) or None; light is the light jobs' host id when rule 9
    moves them off runner, else None; split_runners is the per-job heavy host list
    when split-heavy runs, else None. Raises Refused when the step must fail."""
    why = untrusted_reason(cfg)
    if why:
        raise Refused(why)
    group = cfg["group"]
    if not group:
        raise Refused("runner-group-id is empty: the runner group cannot be checked")
    if not re.fullmatch(r"[1-9][0-9]{0,12}", group):
        raise Refused(f"runner-group-id ({one_line(group, 40)}) is not a positive integer: "
                      "the runner group cannot be checked")
    token = os.environ.get("POOL_PICK_TOKEN", "")
    if not token.strip():
        raise Refused("status unreadable: the token is empty (the secret is not set or not shared with this run)")
    if re.search(r"[\r\n]", token):
        raise Refused("status unreadable: the token has a line break")
    client = Client(token.strip())
    try:
        return read_and_decide(client, cfg)
    finally:
        shutil.rmtree(client.tmp, ignore_errors=True)


def read_and_decide(client, cfg):
    hosts, fallback = read_checked_hosts(client, cfg)
    runner, reason, warn, split_runners = decide(cfg, hosts)
    best, label, note = fast_lane(client, cfg, hosts)
    if best is not None:
        free = best["free"]["heavy"]
        room = f"{free} free heavy slot(s)" if free > 0 else "heavy slots full, it takes the next free one"
        runner, warn, lane, split_runners = best["host"], False, (label, note), None
        reason = f"fast lane: {run_branch()} is marked, {best['host']} takes its heavy jobs on {label} ({room})"
    else:
        lane = None if note is None else (None, note)
    light, why = light_host(cfg, hosts, next(h for h in hosts if h["host"] == runner))
    if light is not None:
        reason = f"{reason}; {why}"
    if fallback is not None:
        warn = True
        reason = f"{reason}; picked by status: {fallback}"
    return runner, reason, warn, hosts, lane, light, split_runners


# --- output ----------------------------------------------------------------

def escape_data(text):
    return text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def append(name, text):
    path = env(name)
    if path:
        with open(path, "a", encoding="utf-8") as f:
            f.write(text)


def detail_line(h):
    classes = " ".join(f"{c}={h['slots'][c]} slots/{h['free'][c]} free" for c in CLASSES)
    note = f" reason={h['note']}" if h["note"] else ""
    fast = f" fast={h['fast']}" if h["fast"] else ""
    return (f"pool-pick detail: {h['host']} state={h['state']} age={h['age']}s "
            f"listed={'yes' if h['listed'] else 'no'} {classes}{fast}{note}")


def lane_line(lane):
    label, note = lane
    rule = f"runs_on_heavy is {label}" if label else "the ordinary label"
    return f"pool-pick fast lane: {one_line(note, 200)}: {rule}"


def report(kind, line, details):
    """The detail lines and the line itself (a kind annotation), in the log and the job summary."""
    for text in details:
        print(text)
    print(f"::{kind} title=pool-pick::{escape_data(line)}")
    append("GITHUB_STEP_SUMMARY", "".join(f"    {s}\n" for s in [line] + details) + "\n")


def warn_each(warnings):
    for warning in warnings:
        print(f"::warning title=pool-pick::{escape_data(one_line(warning))}")


def main():
    # Before any input is checked: a run that then fails still names every old input.
    warn_each(deprecated_warnings())
    try:
        cfg = read_inputs()
    except InputError as exc:
        print(f"::error title=pool-pick::{escape_data(one_line(exc))}")
        append("GITHUB_STEP_SUMMARY", f"    pool-pick: {one_line(exc)}\n\n")
        return 1
    warn_each(cfg["warnings"])
    try:
        runner, reason, warn, hosts, lane, light_on, split_runners = pick(cfg)
    except Refused as exc:
        # No output is written: a job that reads runs_on_* has nothing to run on.
        report("error", f"pool-pick: {cfg['mode']} fails: {one_line(exc, 900)}",
               [detail_line(h) for h in exc.hosts])
        return 1
    reason = one_line(reason, 900)
    n_heavy = cfg["heavy_jobs"]
    light = json.dumps(f"pool-{light_on or runner}-light")
    if lane and lane[0]:
        heavy_jobs_list = [lane[0]] * n_heavy
        heavy_runners_list = [runner] * n_heavy
    elif split_runners is not None:
        heavy_runners_list = split_runners
        heavy_jobs_list = [f"pool-{h}-heavy" for h in split_runners]
    else:
        heavy_runners_list = [runner] * n_heavy
        heavy_jobs_list = [f"pool-{runner}-heavy"] * n_heavy
    heavy = json.dumps(heavy_jobs_list[0], separators=(",", ":"))
    heavy_slowdown = show(cfg["slowdown"][runner]) if cfg["slowdown"] is not None else "1.0"
    heavy_jobs_json = json.dumps(heavy_jobs_list, separators=(",", ":"))
    heavy_runners_json = json.dumps(heavy_runners_list, separators=(",", ":"))
    report("warning" if warn else "notice", f"pool-pick: {cfg['mode']} picks {runner}: {reason}",
           [detail_line(h) for h in hosts] + ([lane_line(lane)] if lane else []))
    append("GITHUB_OUTPUT", f"runner={runner}\nruns_on_heavy={heavy}\nruns_on_light={light}\n"
                            f"reason={reason}\nruns_on_heavy_jobs={heavy_jobs_json}\n"
                            f"heavy_runners={heavy_runners_json}\nheavy_slowdown={heavy_slowdown}\n")
    print(f"runner={runner}\nruns_on_heavy={heavy}\nruns_on_light={light}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
