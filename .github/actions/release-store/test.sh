#!/usr/bin/env bash
# release-store (store.sh): put, get and prune against a stand-in curl that
# keeps a small GitHub in a JSON file: releases with drafts, files and tags.
# No network: the stand-in curl is first on PATH.
# Without an argument the parts run side by side; with one (put, get, prune,
# pages or rest) only that part runs.
# shellcheck disable=SC2016 # jq programs, not shell variables
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if (($# == 0)); then
  pids=()
  for part in put get prune pages rest; do
    bash "$here/test.sh" "$part" &
    pids+=("$!")
  done
  failed=0
  for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
  exit "$failed"
fi
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "release-store test: $*" >&2; exit 1; }
cases=0

mkdir -p "$tmp/bin" "$tmp/runner" "$tmp/ws"
cat > "$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
# Stand-in curl. $FAKE_DIR/state is {visibility, tags: {name: sha}, releases: [...]},
# each release with assets [{id, name, size, state, digest}]; $FAKE_DIR/blob/<id>
# is a file's content. $FAKE_DIR/fail has lines "METHOD PATTERN STATUS message":
# STATUS exitN fails without an answer, lostN does the work first, rawN answers
# N with the message itself, which may be empty or broken JSON. The scripts
# $FAKE_DIR/before and $FAKE_DIR/after run once, before and after the request
# their first line names.
set -euo pipefail
d="$FAKE_DIR"
printf '%s\n' "$@" >> "$d/args"
env >> "$d/env"
cat >> "$d/stdin"
method=GET out="" head="" data="" upload="" url="" accept="" location=no
while (($#)); do
  case "$1" in
    --request) method="$2"; shift ;;
    --output) out="$2"; shift ;;
    --dump-header) head="$2"; shift ;;
    --data) data="${2#@}"; shift ;;
    --upload-file) upload="$2"; shift ;;
    --header) case "$2" in Accept:*) accept="$2" ;; esac; shift ;;
    --location) location=yes ;;
    --write-out | --connect-timeout | --max-time | --speed-limit | --speed-time | --retry | --proto-redir) shift ;;
    --silent | --globoff) ;;
    -*) echo "stand-in curl: unknown option $1" >&2; exit 2 ;;
    *) url="$1" ;;
  esac
  shift
done
case "$url" in
  https://api.github.com/repos/example-org/example-app*) path="${url#https://api.github.com/repos/example-org/example-app}" ;;
  https://uploads.github.com/repos/example-org/example-app/*) path="/upload${url#https://uploads.github.com/repos/example-org/example-app}" ;;
  *) echo "stand-in curl: unexpected URL $url" >&2; exit 2 ;;
esac
printf '%s %s\n' "$method" "$path" >> "$d/calls"

hook() { # before|after
  local m p
  if [[ ! -f "$d/$1" ]]; then return 0; fi
  read -r _ m p < "$d/$1"
  if [[ "$method" == "$m" && "$path" == $p ]]; then
    mv "$d/$1" "$d/$1.run"
    bash "$d/$1.run"
  fi
}
hook before

status=200 link=""
state() { jq "$@" "$d/state"; }
change() { jq "$@" "$d/state" > "$d/state.new" && mv "$d/state.new" "$d/state"; }
answer() { status="$1"; printf '%s' "${2:-}" > "$out"; }
missing() { answer 404 '{"message":"Not Found"}'; }
next_id() { local n; n="$(($(cat "$d/next" 2> /dev/null || echo 1000) + 1))"; echo "$n" > "$d/next"; echo "$n"; }
page() { # JSON-ARRAY: one page of it, with a Link header when more follow
  local n="${path##*&page=}" size="${FAKE_PAGE:-100}"
  answer 200 "$(jq -c --argjson n "$n" --argjson s "$size" '.[($n - 1) * $s : $n * $s]' <<< "$1")"
  if (($(jq length <<< "$1") > n * size)); then
    link="link: <https://api.github.com/x?page=$((n + 1))>; rel=\"next\", <https://api.github.com/x?page=99>; rel=\"last\""
  fi
}
serve() {
  local id tag name item
  case "$method $path" in
    "GET ") answer 200 "$(state -c '{visibility}')" ;;
    "GET /git/ref/tags/"*)
      tag="${path##*/}"
      item="$(state -c --arg t "$tag" '.tags[$t] // empty | {object: {type: "commit", sha: .}}')"
      if [[ -n "$item" ]]; then answer 200 "$item"; else missing; fi ;;
    "DELETE /git/refs/tags/"*)
      tag="${path##*/}"
      if [[ "$(state --arg t "$tag" '.tags | has($t)')" == true ]]; then
        change --arg t "$tag" 'del(.tags[$t])'
        answer 204
      else answer 422 '{"message":"Reference does not exist"}'; fi ;;
    "GET /releases/tags/"*)
      item="$(state -c --arg t "${path##*/}" '.releases[] | select(.tag_name == $t and .draft == false)')"
      if [[ -n "$item" ]]; then answer 200 "$item"; else missing; fi ;;
    "GET /releases?"*) page "$(state -c .releases)" ;;
    "GET /releases/assets/"*)
      [[ "$accept" == "Accept: application/octet-stream" && "$location" == yes ]] || { answer 415; return; }
      if [[ -f "$d/blob/${path##*/}" ]]; then status=200; cp "$d/blob/${path##*/}" "$out"; else missing; fi ;;
    "GET /releases/"*"/assets?"*)
      id="${path#/releases/}"; id="${id%%/*}"
      page "$(state -c --argjson i "$id" '.releases[] | select(.id == $i) | .assets')" ;;
    "POST /releases")
      id="$(next_id)"
      change --argjson i "$id" --slurpfile r "$data" '.releases += [$r[0] + {id: $i, published_at: null, assets: [],
        upload_url: "https://uploads.github.com/repos/example-org/example-app/releases/\($i)/assets{?name,label}"}]'
      answer 201 "$(state -c '.releases[-1]')" ;;
    "POST /upload/releases/"*)
      id="${path#/upload/releases/}"; id="${id%%/*}"; name="${path##*\?name=}"; item="$(next_id)"
      cp "$upload" "$d/blob/$item"
      if [[ -n "${FAKE_DAMAGE:-}" ]]; then tr "$FAKE_DAMAGE" x < "$upload" > "$d/blob/$item"; fi
      if [[ -n "${FAKE_CUT:-}" ]]; then head -c 1 "$upload" > "$d/blob/$item"; fi
      change --argjson i "$id" --argjson a "$item" --arg n "$name" --argjson s "$(($(wc -c < "$d/blob/$item")))" \
        --arg h "sha256:$( (sha256sum "$d/blob/$item" 2> /dev/null || shasum -a 256 "$d/blob/$item") | cut -d ' ' -f 1)" \
        --arg none "${FAKE_NO_DIGEST:-}" '(.releases[] | select(.id == $i) | .assets) +=
          [{id: $a, name: $n, size: $s, state: "uploaded", digest: (if $none == "" then $h else null end)}]'
      answer 201 "$(state -c --argjson i "$id" '.releases[] | select(.id == $i) | .assets[-1]')" ;;
    "PATCH /releases/"*)
      id="${path##*/}"
      tag="$(jq -r .tag_name "$data")"
      if [[ -n "$(state --arg t "$tag" '.releases[] | select(.tag_name == $t and .draft == false) | .id')" ]]; then
        answer 422 '{"message":"Validation Failed","errors":[{"resource":"Release","code":"already_exists","field":"tag_name"}]}'
        return
      fi
      change --argjson i "$id" --slurpfile r "$data" '(.releases[] | select(.id == $i)) |=
        (. + $r[0] + {published_at: "2026-11-18T03:00:00Z"}) | .tags = ({($r[0].tag_name): $r[0].target_commitish} + .tags)'
      answer 200 "$(state -c --argjson i "$id" '.releases[] | select(.id == $i)')" ;;
    "GET /releases/"* | "DELETE /releases/"*)
      id="${path##*/}"
      item="$(state -c --argjson i "$id" '.releases[] | select(.id == $i)')"
      if [[ -z "$item" ]]; then missing
      elif [[ "$method" == GET ]]; then answer 200 "$item"
      else change --argjson i "$id" 'del(.releases[] | select(.id == $i))'; answer 204; fi ;;
    *) echo "stand-in curl: no route $method $path" >&2; exit 2 ;;
  esac
}

fault=""
if [[ -f "$d/fail" ]]; then
  while read -r m p s text; do
    if [[ "$method" == "$m" && "$path" == $p ]]; then fault="$s"; message="$text"; break; fi
  done < "$d/fail"
fi
case "$fault" in
  exit*) exit "${fault#exit}" ;;
  "" | lost*) serve ;;
  raw*) answer "${fault#raw}" "$message" ;;
  *) answer "$fault" "$(jq -nc --arg m "$message" '{message: $m}')" ;;
esac
{
  printf 'HTTP/2 %s\r\ndate: Wed, 18 Nov 2026 03:00:00 GMT\r\n' "$status"
  if [[ -n "$link" ]]; then printf '%s\r\n' "$link"; fi
  if [[ -f "$d/ratelimit" && "$fault" == 403 ]]; then printf 'x-ratelimit-remaining: 0\r\n'; fi
  printf '\r\n'
} > "$head"
hook after
case "$fault" in lost*) exit "${fault#lost}" ;; esac
printf '%s' "$status"
EOF
chmod +x "$tmp/bin/curl"
# jq 1.6 ends with 0 where jq 1.7 ends with 4: -e with nothing to read. This one
# always does.
mkdir "$tmp/jq16"
printf '%s\n' '#!/usr/bin/env bash' 'code=0' "'$(command -v jq)' \"\$@\" || code=\$?" \
  'if ((code == 4)); then code=0; fi' 'exit "$code"' > "$tmp/jq16/jq"
chmod +x "$tmp/jq16/jq"
jq16="PATH=$tmp/jq16:$tmp/bin:$PATH"

sha_a=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
sha_b=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
rc="rc-$sha_a"
sha() { (sha256sum "$1" 2> /dev/null || shasum -a 256 "$1") | cut -d ' ' -f 1; }

reset() { # an empty private repository and two files to upload
  rm -rf "$tmp/gh" "$tmp/ws"
  mkdir -p "$tmp/gh/blob" "$tmp/ws/out dir"
  echo '{"visibility":"private","tags":{},"releases":[]}' > "$tmp/gh/state"
  printf 'the package\n' > "$tmp/ws/out dir/app.tar.gz"
  printf '{"ok":true}\n' > "$tmp/ws/proof.json"
  sums="$(printf '{"app.tar.gz":"%s","proof.json":"%s"}' "$(sha "$tmp/ws/out dir/app.tar.gz")" "$(sha "$tmp/ws/proof.json")")"
}
change() { jq "$@" "$tmp/gh/state" > "$tmp/gh/state.new"; mv "$tmp/gh/state.new" "$tmp/gh/state"; }
state() { jq -r "$@" "$tmp/gh/state"; }

store() { # ACTION [VAR=VALUE ...] (without RELEASE_STORE_): sets code, out, calls
  local var vars=()
  local act="$1"
  shift
  for var in "$@"; do
    case "$var" in GITHUB_* | FAKE_* | PATH=*) vars+=("$var") ;; *) vars+=("RELEASE_STORE_$var") ;; esac
  done
  code=0
  : > "$tmp/out"
  : > "$tmp/summary"
  rm -f "$tmp/gh/calls" "$tmp/gh/args" "$tmp/gh/stdin" "$tmp/gh/env"
  out="$(cd "$tmp/ws" && env -i PATH="$tmp/bin:$PATH" HOME="$HOME" FAKE_DIR="$tmp/gh" RUNNER_TEMP="$tmp/runner" \
    GITHUB_REPOSITORY=example-org/example-app GITHUB_SHA="$sha_a" GITHUB_RUN_ID=77 GITHUB_OUTPUT="$tmp/out" \
    GITHUB_STEP_SUMMARY="$tmp/summary" RELEASE_STORE_ACTION="$act" RELEASE_STORE_TOKEN=sekrit-token-value \
    ${vars[@]+"${vars[@]}"} bash "$here/store.sh" 2>&1)" || code=$?
  calls="$(cat "$tmp/gh/calls" 2> /dev/null || true)"
  # On every run: the token is only on curl's stdin, and nothing is left behind.
  if grep -rqs sekrit "$tmp/out" "$tmp/summary" "$tmp/gh/args" "$tmp/gh/env" "$tmp/gh/state" || [[ "$out" == *sekrit* ]]; then
    fail "the token leaked"
  fi
  if [[ -n "$calls" ]]; then grep -qx 'Authorization: Bearer sekrit-token-value' "$tmp/gh/stdin" || fail "no token on stdin"; fi
  [[ -z "$(ls -A "$tmp/runner")" ]] || fail "temporary files stay: $(ls -A "$tmp/runner")"
}
files=$'out dir/app.tar.gz\n\n  proof.json  '
put() { store put TAG="$rc" FILES="$files" "$@"; }
got() { sed -n "s/^$1=//p" "$tmp/out"; }
ok() { # CASE
  cases=$((cases + 1))
  [[ "$code" == 0 ]] || fail "$1: exit $code"$'\n'"$out"
}
no() { # CASE TEXT: fails, with TEXT in an error annotation and the summary, and no output
  cases=$((cases + 1))
  [[ "$code" == 1 ]] || fail "$1: exit $code, want 1"$'\n'"$out"
  grep '^::error title=release-store::' <<< "$out" | grep -qF -- "$2" || fail "$1: no error with '$2'"$'\n'"$out"
  grep -qF -- "$2" "$tmp/summary" || fail "$1: not in the summary"
  [[ ! -s "$tmp/out" ]] || fail "$1: wrote an output"
}
is() { [[ "$2" == "$3" ]] || fail "$1: got '$2', want '$3'"; }
has() { grep -qF -- "$3" <<< "$2" || fail "$1: no '$3' in"$'\n'"$2"; }
hasnt() { if grep -qE -- "$3" <<< "$2"; then fail "$1: '$3' in"$'\n'"$2"; fi; }
unchanged() { [[ "$(state -c .)" == "$2" ]] || fail "$1: the state changed: $(state -c .)"; }

# --- put -----------------------------------------------------------------------

test_put() {
  reset
  put
  ok "put"
  is "put tag" "$(got tag)" "$rc"
  is "put sha256" "$(got sha256)" "$sums"
  is "put release" "$(state -c '.releases | map({tag_name, draft, prerelease, make_latest, target_commitish, files: (.assets | map(.name))})')" \
    "[{\"tag_name\":\"$rc\",\"draft\":false,\"prerelease\":true,\"make_latest\":\"false\",\"target_commitish\":\"$sha_a\",\"files\":[\"app.tar.gz\",\"proof.json\"]}]"
  has "put body" "$(state '.releases[0].body')" "release-store created=2026-11-18T03:00:00Z run=77 commit=$sha_a"
  is "put publishes last" "$(tail -n 1 <<< "$calls" | cut -d ' ' -f 1)" PATCH

  # The same tag again: same files succeed and change nothing, others fail.
  before="$(state -c .)"
  put
  ok "put again"
  is "put again sha256" "$(got sha256)" "$sums"
  has "put again" "$out" "already published with the same files"
  unchanged "put again" "$before"
  hasnt "put again only reads" "$calls" '^(POST|PATCH|DELETE)'
  printf 'another package\n' > "$tmp/ws/out dir/app.tar.gz"
  put
  no "other content" "tag $rc already exists with other content; it was not changed: app.tar.gz has sha256 $(sha "$tmp/ws/out dir/app.tar.gz"), the release has $(jq -r '."app.tar.gz"' <<< "$sums")"
  unchanged "other content" "$before"
  printf 'the package\n' > "$tmp/ws/out dir/app.tar.gz"
  put FILES=proof.json
  no "a file less" "app.tar.gz is only in the release"
  printf 'x' > "$tmp/ws/more.txt"
  put FILES="$files"$'\nmore.txt'
  no "a file more" "more.txt is not in the release"
  unchanged "a file more" "$before"
  put FAKE_PAGE=1
  ok "put again, the file list on two pages"
  change '.releases[0].assets[1].state = "starter"'
  put
  no "an incomplete file in the release" "not uploaded completely"
  change '.releases[0].assets[1].state = "uploaded" | .releases[0].prerelease = false'
  put
  no "a full release" "already exists as a full release"

  # GitHub gives no digest: the released file is downloaded and hashed.
  reset
  put FAKE_NO_DIGEST=1
  ok "put without digests"
  put
  ok "put again without digests"
  has "put again without digests" "$calls" "GET /releases/assets/"
  printf 'another package\n' > "$tmp/ws/out dir/app.tar.gz"
  put
  no "other content without digests" "app.tar.gz has sha256"

  # A failure on the way publishes nothing, removes the draft, and can be retried.
  for fault in "POST /upload/*proof.json 502 Bad_Gateway" "POST /upload/*proof.json exit55" "PATCH /releases/* 500 oops"; do
    reset
    echo "$fault" > "$tmp/gh/fail"
    put
    no "$fault" "publish"
    is "$fault: nothing stays" "$(state -c '[.releases, .tags]')" '[[],{}]'
    store get TAG="$rc" SHA256="$sums" DEST=in
    no "$fault: get" "there is no published release $rc"
    [[ ! -e "$tmp/ws/in" ]] || fail "$fault: get left files"
    rm "$tmp/gh/fail"
    put
    ok "$fault: retried"
  done
  reset
  for damage in FAKE_DAMAGE=k FAKE_CUT=1; do
    put "$damage"
    no "a stored file that differs, $damage" "GitHub did not store app.tar.gz as it was sent"
    is "a stored file that differs, $damage" "$(state -c .releases)" '[]'
  done
  # Without a digest in the answer the draft's file is downloaded and hashed.
  put FAKE_NO_DIGEST=1 FAKE_DAMAGE=k
  no "no digest, a stored file of the same size differs" "GitHub did not store app.tar.gz as it was sent"
  is "no digest, a stored file of the same size differs" "$(state -c '[.releases, .tags]')" '[[],{}]'
  hasnt "no digest, a stored file of the same size differs" "$calls" '^PATCH'
  echo "GET /releases/assets/* 502 Bad Gateway" > "$tmp/gh/fail"
  put FAKE_NO_DIGEST=1
  no "no digest, the check cannot download" "cannot download app.tar.gz of $rc: HTTP 502"
  is "no digest, the check cannot download" "$(state -c '[.releases, .tags]')" '[[],{}]'

  # The draft cannot be removed either (a killed runner looks the same): get does not see it.
  reset
  printf '%s\n' "POST /upload/*proof.json 502 Bad" "DELETE /releases/* 500 oops" > "$tmp/gh/fail"
  put
  no "a draft stays" "cannot upload proof.json"
  has "a draft stays" "$out" "::warning title=release-store::release-store put: the unfinished draft"
  is "a draft stays" "$(state '.releases[0].draft')" true
  store get TAG="$rc" UNVERIFIED=true DEST=in
  no "get of a draft" "there is no published release"
  rm "$tmp/gh/fail"
  put
  ok "put next to an old draft"
  is "put next to an old draft" "$(state -c '.releases | map(.draft)')" '[true,false]'

  # The answer to the publish request is lost, or another job publishes first.
  reset
  echo "PATCH /releases/* lost56" > "$tmp/gh/fail"
  put
  ok "the publish answer is lost"
  is "the publish answer is lost" "$(state -c '.releases | map(.draft)')" '[false]'
  race() { # DIGEST-OF-APP
    cat > "$tmp/gh/before" <<EOF
# PATCH /releases/*
jq '.releases += [{id: 5, tag_name: "$rc", draft: false, prerelease: true, assets: [
  {id: 6, name: "app.tar.gz", size: 12, state: "uploaded", digest: "sha256:$1"},
  {id: 7, name: "proof.json", size: 12, state: "uploaded", digest: "sha256:$(jq -r '."proof.json"' <<< "$sums")"}]}]' \
  "$tmp/gh/state" > "$tmp/gh/s" && mv "$tmp/gh/s" "$tmp/gh/state"
EOF
  }
  reset
  race "$(jq -r '."app.tar.gz"' <<< "$sums")"
  put
  ok "another job published the same files"
  is "another job published the same files" "$(state -c '.releases | map(.id)')" '[5]'
  reset
  race "$(printf '%064d' 0)"
  put
  no "another job published other files" "already exists with other content"
  is "another job published other files" "$(state -c '.releases | map(.id)')" '[5]'

  # An answer without the value that is needed is not "there is none", and the next
  # request is not made with null.
  for answer in "raw200 " 'raw200 {"prerelease":true,"draft":false}' 'raw200 {"id":'; do
    reset
    echo "GET /releases/tags/* $answer" > "$tmp/gh/fail"
    put "$jq16"
    no "looking up the release: $answer" "cannot look up the release $rc: HTTP 200 (the answer lacks"
    is "looking up the release: $answer" "$(tail -n 1 <<< "$calls")" "GET /releases/tags/$rc"
  done
  for answer in "raw201 " 'raw201 {"upload_url":"https://uploads.github.com/repos/example-org/example-app/releases/1/assets{?name,label}"}'; do
    reset
    echo "POST /releases $answer" > "$tmp/gh/fail"
    put "$jq16"
    no "creating the draft: $answer" "cannot create the release $rc: HTTP 201 (the answer lacks"
    is "creating the draft: $answer" "$(tail -n 1 <<< "$calls")" "POST /releases"
  done
  reset
  echo "POST /upload/* raw201 " > "$tmp/gh/fail"
  put "$jq16"
  no "an empty answer to the upload" "GitHub did not store app.tar.gz as it was sent"
  hasnt "an empty answer to the upload" "$calls" '^PATCH'
  reset
  echo "PATCH /releases/* raw200 " > "$tmp/gh/fail"
  put "$jq16"
  no "an empty answer to the publishing" "GitHub did not publish $rc as a prerelease"

  # The tag alone exists.
  reset
  change --arg t "$rc" --arg s "$sha_a" '.tags[$t] = $s'
  put
  ok "the tag exists on the commit"
  reset
  change --arg t "$rc" --arg s "$sha_b" '.tags[$t] = $s'
  put
  no "the tag exists elsewhere" "tag $rc already exists on $sha_b, not on $sha_a"
  hasnt "the tag exists elsewhere" "$calls" '^POST'
  put TARGET=main
  ok "a target of the caller's choice"
  is "target" "$(state '.releases[0].target_commitish')" main
  store put TAG=ci-soak-test-77 FILES=proof.json GITHUB_SHA="$sha_b"
  ok "a ci tag"
  is "a ci tag" "$(state '.tags["ci-soak-test-77"]')" "$sha_b"

  # Public repositories need allow-public.
  for visibility in public null; do
    reset
    change --arg v "$visibility" '.visibility = $v'
    put
    no "$visibility" "anyone could download the files"
    is "$visibility" "$(state -c .releases)" '[]'
    put ALLOW_PUBLIC=false
    no "$visibility, false" "allow-public"
    put ALLOW_PUBLIC=true
    ok "$visibility, allowed"
  done
  reset
  change '.visibility = "internal"'
  put
  ok internal

  # Files that cannot be stored are refused before any request.
  reset
  dd if=/dev/zero of="$tmp/ws/big" bs=1 count=0 seek=2147483648 2> /dev/null
  : > "$tmp/ws/empty"
  printf x > "$tmp/ws/a b"
  printf x > "$tmp/ws/.hidden"
  mkdir "$tmp/ws/two"
  printf x > "$tmp/ws/two/proof.json"
  bad_file() { # CASE FILES TEXT
    store put TAG="$rc" FILES="$2"
    no "$1" "$3"
    is "$1: requests" "$calls" ""
  }
  bad_file "2 GiB" $'proof.json\nbig' "big has 2147483648 bytes; GitHub takes only files under 2 GiB"
  bad_file "an empty file" empty "empty is empty"
  bad_file "a missing file" nope.txt "nope.txt is not a file"
  bad_file "a pattern" '*.json' "not patterns"
  bad_file "a directory" two "two is not a file"
  bad_file "a space in the name" "a b" "GitHub may rename 'a b'"
  bad_file "a leading period" .hidden "GitHub may rename"
  bad_file "two of a name" $'proof.json\ntwo/proof.json' "two files are named proof.json"
  bad_file "no files" $'\n \n' "files is empty"
  rm "$tmp/ws/big"

  for bad in "" v1.0.0 rc- "rc-${sha_a:1}" "rc-${sha_a}0" ci-77 ci-soak- ci--77 "ci-a..b-7" "ci-a/b-7" "ci-soak-7 " $'ci-soak-7\nx'; do
    for act in put get; do
      store "$act" TAG="$bad" FILES=proof.json UNVERIFIED=
      no "$act tag '$bad'" "tag must be rc-"
      is "$act tag '$bad': requests" "$calls" ""
    done
  done

  # What went wrong is in the message.
  reset
  denied() { # FAULT TEXT
    echo "$1" > "$tmp/gh/fail"
    put
    no "$1" "$2"
    rm "$tmp/gh/fail"
  }
  denied "POST /releases 403 Resource not accessible by integration" "HTTP 403: Resource not accessible by integration (the token may lack permission: this job needs 'permissions: contents: write')"
  denied "POST /releases 404 Not Found" "workflow files of $sha_a differ from the default branch's"
  denied "POST /releases 401 Bad credentials" "HTTP 401: Bad credentials (the token is not valid"
  denied "GET /releases/tags/* exit28" "no complete answer from GitHub (curl exit 28)"
  denied "GET /git/ref/* 500 oops" "cannot look up the tag"
  : > "$tmp/gh/ratelimit"
  denied "POST /releases 403 API rate limit exceeded" "rate limit is used up"
  rm "$tmp/gh/ratelimit"
  denied "POST /releases 403 50% ::error::x" "HTTP 403: 50%25 ::error::x"
}

# --- get -----------------------------------------------------------------------

test_get() {
  reset
  put
  get() { store get TAG="$rc" DEST=in "$@"; }
  get SHA256="$sums" GITHUB_RUN_ID=78
  ok "get"
  is "get sha256" "$(got sha256)" "$sums"
  is "get tag" "$(got tag)" "$rc"
  cmp "$tmp/ws/in/app.tar.gz" "$tmp/ws/out dir/app.tar.gz" || fail "get: content"
  is "get files" "$(cd "$tmp/ws/in" && printf '%s ' *)" "app.tar.gz proof.json "
  hasnt "get only reads" "$calls" '^(POST|PATCH|DELETE)'
  get SHA256="$sums"
  no "a file is there" "in/app.tar.gz already exists; it was not changed"
  rm -r "$tmp/ws/in"
  get SHA256="$sums" FILES=proof.json
  ok "one file"
  is "one file" "$(ls -A "$tmp/ws/in")" proof.json
  rm -r "$tmp/ws/in"
  get SHA256="$sums" FAKE_PAGE=1
  ok "get, the file list on two pages"
  rm -r "$tmp/ws/in"

  # The second file is wrong: neither is kept.
  get SHA256="$(jq -c '."proof.json" = "'"$(printf '%064d' 0)"'"' <<< "$sums")"
  no "wrong sha256" "sha256 of proof.json in $rc does not match: expected $(printf '%064d' 0), got $(jq -r '."proof.json"' <<< "$sums")"
  [[ ! -e "$tmp/ws/in" ]] || fail "wrong sha256: files stay"
  # The file was replaced in the release, digest and all.
  cp "$tmp/gh/state" "$tmp/kept"
  blob="$(state '.releases[0].assets[0].id')"
  printf 'the pAckage\n' > "$tmp/gh/blob/$blob"
  change --arg h "sha256:$(sha "$tmp/gh/blob/$blob")" '.releases[0].assets[0].digest = $h'
  get SHA256="$sums"
  no "a replaced file" "sha256 of app.tar.gz in $rc does not match"
  [[ ! -e "$tmp/ws/in" ]] || fail "a replaced file: files stay"
  # Without sha256 that goes unnoticed, as README says; what GitHub stores must still arrive.
  get
  no "no sha256" "sha256 is empty"
  is "no sha256: requests" "$calls" ""
  get UNVERIFIED=true
  ok "unverified"
  has "unverified" "$out" "::warning title=release-store::release-store get: $rc, not checked against an expected sha256"
  is "unverified files" "$(cd "$tmp/ws/in" && printf '%s ' *)" "app.tar.gz proof.json "
  rm -r "$tmp/ws/in"
  cp "$tmp/kept" "$tmp/gh/state"
  get UNVERIFIED=true
  no "unverified, damaged on the way" "does not match"
  change '.releases[0].assets[0].digest = null'
  get UNVERIFIED=true
  no "unverified, nothing to compare with" "GitHub reports no digest for app.tar.gz"
  [[ ! -e "$tmp/ws/in" ]] || fail "unverified, nothing to compare with: files stay"
  cp "$tmp/kept" "$tmp/gh/state"
  printf 'short' > "$tmp/gh/blob/$blob"
  get SHA256="$sums"
  no "a short download" "the download of app.tar.gz of $rc is incomplete"
  [[ ! -e "$tmp/ws/in" ]] || fail "a short download: files stay"
  printf 'the package\n' > "$tmp/gh/blob/$blob"
  change '.releases[0].prerelease = false'
  get SHA256="$sums"
  no "get of a full release" "$rc is not a prerelease"
  hasnt "get of a full release" "$calls" assets
  [[ ! -e "$tmp/ws/in" ]] || fail "get of a full release: files stay"
  cp "$tmp/kept" "$tmp/gh/state"

  # The files are checked but cannot be moved to dest: none stays.
  cat > "$tmp/bin/mv" <<'EOF'
#!/usr/bin/env bash
case "${*: -1}" in in/proof.json) printf partial > in/proof.json; exit 1 ;; esac
exec /bin/mv "$@"
EOF
  chmod +x "$tmp/bin/mv"
  get SHA256="$sums"
  no "dest is full" "cannot write in/proof.json. No file was kept"
  is "dest is full" "$(ls -A "$tmp/ws/in")" ""
  rm "$tmp/bin/mv"

  get UNVERIFIED=true SHA256="$sums"
  no "both" "exclude each other"
  for bad in nope ' ' '{}' '[]' '{"app.tar.gz":"abc"}' '{"app.tar.gz":1}' '{"../x":"'"$(printf '%064d' 0)"'"}'; do
    get SHA256="$bad" "$jq16"
    no "sha256 $bad" "sha256 must be a JSON object"
  done
  get SHA256="$sums" FILES=other.txt
  no "a name without sha256" "sha256 has no entry for other.txt"
  get UNVERIFIED=true FILES=other.txt
  no "a name not in the release" "has no file other.txt"
  change '.releases[0].assets[0].name = "../../evil"'
  get UNVERIFIED=true
  no "a path as a name" "a name put would not upload"
  store get TAG="rc-$sha_b" SHA256="$sums"
  no "no such release" "there is no published release rc-$sha_b"
  has "no such release" "$out" "'permissions: contents: read'"
  echo "GET /releases/tags/* 403 Forbidden" > "$tmp/gh/fail"
  get SHA256="$sums"
  no "get without permission" "this job needs 'permissions: contents: read'"
  rm "$tmp/gh/fail"
}

# --- prune ---------------------------------------------------------------------

# The stand-in's clock is 2026-11-18T03:00:00Z; 30 days before is 2026-10-19T03:00:00Z.
old=2026-10-01T00:00:00Z
release() { # ID TAG PUBLISHED [JQ-PATCH]: and its tag
  change --argjson i "$1" --arg t "$2" --arg p "$3" ".tags[\$t] = \"x\" | .releases += [{id: \$i, tag_name: \$t, draft: false,
    prerelease: true, created_at: \"2020-01-01T00:00:00Z\", published_at: \$p, body: \"\", assets: []} | ${4:-.}]"
}
prune() { store prune PREFIX=ci-soak- DAYS=30 "$@"; }
hook() { # before|after "METHOD PATTERN" JQ-PATCH: somebody else changes the state then
  printf '%s\n' "# $2" "jq '$3' '$tmp/gh/state' > '$tmp/gh/s' && mv '$tmp/gh/s' '$tmp/gh/state'" > "$tmp/gh/$1"
}

test_prune() {
  world() {
    reset
    release 1 ci-soak-100 "$old"
    release 3 ci-soak-102 2026-10-19T03:00:00Z      # exactly 30 days
    release 4 ci-soak-103 "$old" '.prerelease = false'
    release 5 ci-soak-long-104 "$old"               # another workflow
    release 6 "rc-$sha_a" "$old"
    release 7 v1.0.0 "$old"
    release 8 ci-soak-extra "$old"                  # no run id
    release 9 "rc-$sha_b" "$old" '.prerelease = false'
    release 2 ci-soak-101 2026-10-19T02:59:59Z      # last, so on the last page
  }
  ids() { state -c '.releases | map(.id)'; }
  world
  before="$(state -c .)"
  prune DRY_RUN=true
  ok "dry run"
  is "dry run" "$(got pruned)" '["ci-soak-100","ci-soak-101"]'
  has "dry run" "$out" "release-store prune: would delete ci-soak-100, prerelease since $old"
  unchanged "dry run" "$before"
  hasnt "dry run only reads" "$calls" '^(POST|PATCH|DELETE)'
  for size in 100 2; do # one page, and five pages
    world
    prune FAKE_PAGE="$size"
    ok "prune, page size $size"
    is "prune" "$(got pruned)" '["ci-soak-100","ci-soak-101"]'
    is "prune releases" "$(ids)" '[3,4,5,6,7,8,9]'
    is "prune tags" "$(state -c '.tags | keys')" "[\"ci-soak-102\",\"ci-soak-103\",\"ci-soak-extra\",\"ci-soak-long-104\",\"rc-$sha_a\",\"rc-$sha_b\",\"v1.0.0\"]"
  done
  prune
  ok "nothing to prune"
  is "nothing to prune" "$(got pruned)" '[]'
  prune PREFIX=rc-
  ok "prune rc-"
  is "prune rc-" "$(ids)" '[3,4,5,7,8,9]'

  # The whole list comes before the first delete.
  world
  echo "DELETE /releases/* 403 Resource not accessible by integration" > "$tmp/gh/fail"
  prune
  no "prune without permission" "deleted 0 of 2, then cannot delete the release ci-soak-100: HTTP 403"
  has "prune without permission" "$out" "'permissions: contents: write'"
  has "listed first" "$out" "to delete ci-soak-101"
  is "listed first" "$(ids)" '[1,3,4,5,6,7,8,9,2]'
  world
  echo "DELETE /git/refs/* 422 Repository rule violations found" > "$tmp/gh/fail"
  prune
  no "the tag cannot be deleted" "deleted the release ci-soak-100 but not its tag"
  rm "$tmp/gh/fail"
  world
  change 'del(.tags["ci-soak-100"])'
  prune
  ok "the tag is already gone"
  is "the tag is already gone" "$(ids)" '[3,4,5,6,7,8,9]'

  # Made a full release after the list was read.
  world
  hook before "GET /releases/2" '(.releases[] | select(.id == 2)).prerelease = false'
  prune
  ok "made a full release meanwhile"
  is "made a full release meanwhile" "$(got pruned)" '["ci-soak-100"]'
  is "made a full release meanwhile" "$(ids)" '[3,4,5,6,7,8,9,2]'
  has "made a full release meanwhile" "$out" "ci-soak-101 changed after the list was read"

  # Drafts: only the ones put made, by the date in their body, and never the tag.
  reset
  release 1 ci-soak-100 2026-11-18T00:00:00Z
  draft() { release "$1" ci-soak-100 "$old" ".draft = true | .published_at = null | .body = \"$2\""; }
  draft 2 "release-store created=$old run=1 commit=x"
  draft 3 "release-store created=2026-11-18T00:00:00Z run=1 commit=x"
  draft 4 "notes by hand"
  prune
  ok "prune drafts"
  is "prune drafts" "$(ids)" '[1,3,4]'
  is "prune drafts keeps the tag" "$(state -c '.tags | keys')" '["ci-soak-100"]'
  reset
  draft 2 "release-store created=$old run=1 commit=x"
  prune
  ok "a draft and a tag without a release"
  is "a draft and a tag without a release" "$(state -c '[.releases, (.tags | keys)]')" '[[],["ci-soak-100"]]'

  # What the list said no longer holds when the turn comes: every rule counts again.
  meanwhile() { # CASE JQ-PATCH-OF-RELEASE-2
    hook before "GET /releases/2" "(.releases[] | select(.id == 2)) |= ($2)"
    prune
    ok "$1 meanwhile"
    is "$1 meanwhile" "$(ids)" '[2]'
    is "$1 meanwhile" "$(got pruned)" '[]'
    has "$1 meanwhile" "$out" "ci-soak-100 changed after the list was read; it was not deleted"
    hasnt "$1 meanwhile" "$calls" '^DELETE'
  }
  for edit in "notes by hand" "release-store created=2026-11-18T00:00:00Z run=1 commit=x"; do
    reset
    draft 2 "release-store created=$old run=1 commit=x"
    meanwhile "draft text '$edit'" ".body = \"$edit\""
  done
  reset
  draft 2 "release-store created=$old run=1 commit=x"
  meanwhile "draft published" '.draft = false | .published_at = "2026-11-18T02:00:00Z"'
  for edit in '.published_at = "2026-11-18T02:00:00Z"' '.tag_name = "v1.0.0"' '.tag_name = "ci-soak-101"'; do
    reset
    release 2 ci-soak-100 "$old"
    meanwhile "$edit" "$edit"
  done

  # The tag is used again between the two deletions, or that cannot be told: it stays.
  between() { # CASE JQ-PATCH WARNING
    reset
    release 1 ci-soak-100 "$old"
    release 2 ci-soak-101 "$old"
    hook after "DELETE /releases/1" "$2"
    prune
    ok "$1 in between"
    is "$1 in between" "$(state -c '.tags | keys')" '["ci-soak-100"]'
    is "$1 in between" "$(got pruned)" '["ci-soak-100","ci-soak-101"]'
    has "$1 in between" "$out" "$3"
  }
  new='{id: 9, tag_name: "ci-soak-100", draft: false, prerelease: false, assets: []}'
  between "a full release" ".releases += [$new]" "but kept its tag: another release uses it now"
  is "a full release in between" "$(ids)" '[9]'
  between "a new prerelease" ".releases += [$new | .prerelease = true]" "but kept its tag: another release uses it now"
  between "a moved tag" '.tags["ci-soak-100"] = "y"' "but kept its tag: it points elsewhere now"
  reset
  release 1 ci-soak-100 "$old"
  change 'del(.tags["ci-soak-100"])'
  hook after "DELETE /releases/1" '.tags["ci-soak-100"] = "y"'
  prune
  ok "a new tag in between"
  is "a new tag in between" "$(state -c .tags)" '{"ci-soak-100":"y"}'
  for fault in "GET /git/ref/*" "GET /releases/tags/*"; do
    for answer in "500 oops" exit28; do
      reset
      release 1 ci-soak-100 "$old"
      printf '%s\n' "# DELETE /releases/1" "echo '$fault $answer' > '$tmp/gh/fail'" > "$tmp/gh/after"
      prune
      no "$fault $answer in between" "deleted the release ci-soak-100 but kept its tag"
      is "$fault $answer in between" "$(state -c .tags)" '{"ci-soak-100":"x"}'
      hasnt "$fault $answer in between" "$calls" '^DELETE /git'
    done
  done
  reset
  release 1 ci-soak-100 "$old"
  echo "GET /git/ref/* 500 oops" > "$tmp/gh/fail"
  prune
  no "the tag cannot be read" "cannot look up the tag ci-soak-100"
  is "the tag cannot be read" "$(ids)" '[1]'
  # An answer without a SHA that can be read is not "there is no tag".
  for answer in "200 no object" 'raw200 {"object":{"sha":null}}' 'raw200 {"object":{"sha":""}}' 'raw200 {"object":{"sha":7}}' \
    'raw200 {"object":' "raw200 "; do
    reset
    release 1 ci-soak-100 "$old"
    before="$(state -c .)"
    echo "GET /git/ref/* $answer" > "$tmp/gh/fail"
    prune "$jq16"
    no "no SHA before: $answer" "deleted 0 of 1, then cannot look up the tag ci-soak-100: HTTP 200"
    hasnt "no SHA before: $answer" "$calls" '^DELETE'
    unchanged "no SHA before: $answer" "$before"
    reset
    release 1 ci-soak-100 "$old"
    hook after "DELETE /releases/1" '.tags["ci-soak-100"] = "y"'
    echo "echo 'GET /git/ref/* $answer' > '$tmp/gh/fail'" >> "$tmp/gh/after"
    prune "$jq16"
    no "no SHA in between: $answer" "deleted the release ci-soak-100 but kept its tag: cannot look up the tag"
    is "no SHA in between: $answer" "$(state -c '[.releases, .tags]')" '[[],{"ci-soak-100":"y"}]'
    hasnt "no SHA in between: $answer" "$calls" '^DELETE /git'
  done
  # A release without an id cannot be looked at again, so the list is not used.
  for dry in true false; do
    world
    change 'del(.releases[0].id)'
    before="$(state -c .)"
    prune DRY_RUN="$dry"
    no "a release without an id, dry-run $dry" "cannot read the releases: the answer is not a list"
    unchanged "a release without an id, dry-run $dry" "$before"
  done
  world
  echo "GET /releases\\?*page=2 raw200 " > "$tmp/gh/fail"
  prune FAKE_PAGE=2 "$jq16"
  no "an empty page" "cannot read the releases: the answer is not a list"
  hasnt "an empty page" "$calls" '^DELETE'
  rm "$tmp/gh/fail"

  world
  for bad in "" v r rc ci ci- "rc-a" "ci-soak" "ci-*-" " ci-soak-" "ci-soak-/" .; do
    prune PREFIX="$bad"
    no "prefix '$bad'" "prefix must be rc- or ci-<workflow>-"
    is "prefix '$bad': requests" "$calls" ""
  done
  for bad in "" 0 -1 1.5 07 10000 x; do
    prune DAYS="$bad"
    no "days '$bad'" "days must be 1 to 9999"
  done
  prune DRY_RUN=yes
  no "dry-run yes" "dry-run must be true or false"
  echo "GET /releases\\?* 200 not a list" > "$tmp/gh/fail"
  prune
  no "not a list" "the answer is not a list"
  echo "GET /releases\\?*page=2 502 Bad Gateway" > "$tmp/gh/fail"
  prune FAKE_PAGE=2
  no "a page is missing" "cannot read the releases: HTTP 502"
  rm "$tmp/gh/fail"
  is "refusals delete nothing" "$(ids)" '[1,3,4,5,6,7,8,9,2]'
}

# --- a list longer than the 100 pages that are read ----------------------------

test_pages() {
  reset
  release 1 ci-soak-100 "$old"
  change '.releases += [range(99) | {id: (. + 10), tag_name: "v\(.)", draft: false, prerelease: false,
    published_at: "2026-11-18T00:00:00Z", assets: []}]'
  release 2 ci-soak-101 "$old"
  before="$(state -c .)"
  for dry in true false; do
    prune FAKE_PAGE=1 DRY_RUN="$dry"
    no "101 pages, dry-run $dry" "more than 100 pages"
    hasnt "101 pages, dry-run $dry" "$calls" '^DELETE'
    unchanged "101 pages, dry-run $dry" "$before"
  done
  change 'del(.releases[1])'
  prune FAKE_PAGE=1
  ok "100 pages"
  is "100 pages" "$(got pruned)" '["ci-soak-100","ci-soak-101"]'
}

# --- the rest ------------------------------------------------------------------

test_rest() {
  store push
  no "an unknown action" "action must be put, get or prune"
  store put TAG="$rc" FILES=proof.json TOKEN=
  no "no token" "token is empty"
  store put TAG="$rc" FILES=proof.json TOKEN=$'a\nb'
  no "a token of two lines" "token contains white space"
  mkdir "$tmp/few"
  for tool in bash cat cut dd grep mkdir mktemp mv rm sed tail tr wc; do ln -s "$(command -v "$tool")" "$tmp/few/$tool"; done
  store put TAG="$rc" FILES=proof.json PATH="$tmp/few"
  no "a missing tool" "this runner has no curl"

  # action.yml: inputs reach the script through env only, and every one does.
  ruby -ryaml -e '
    action = YAML.load_file(ARGV[0])
    step = action.fetch("runs").fetch("steps").fetch(0)
    abort("one step expected") unless action["runs"]["steps"].size == 1
    abort("an expression in run") if step.fetch("run").include?("${{")
    want = action.fetch("inputs").keys.to_h { |i| ["RELEASE_STORE_#{i.upcase.tr("-", "_")}", "${{ inputs.#{i} }}"] }
    abort("env and inputs differ") unless step.fetch("env") == want
    script = File.read(ARGV[1])
    want.each_key { |name| abort("store.sh does not read #{name}") unless script.include?("${#{name}:-") }
  ' "$here/action.yml" "$here/store.sh" || fail "action.yml"
  cases=$((cases + 1))
}

case "$1" in
  put | get | prune | pages | rest) "test_$1" ;;
  *) fail "unknown part $1" ;;
esac
echo "release-store $1: $cases cases ok"
