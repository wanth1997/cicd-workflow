#!/usr/bin/env bash
# release-store: hand files from one run to another through a prerelease in the
# caller's own repository (GITHUB_REPOSITORY).
#
# put    uploads into a draft and publishes it only when every file is there.
#        A draft has no public tag, so get never sees half an upload. A tag that
#        is already published is compared by sha256: the same files succeed,
#        anything else fails, and nothing published is ever changed.
# get    downloads to a temporary directory, checks every sha256, and only then
#        moves the files to dest.
# prune  lists, then deletes, prereleases of one exact tag form that are older
#        than days, with their tags. Never a full release.
#
# Inputs arrive as RELEASE_STORE_* variables. The token reaches curl on stdin
# only (--header @-): never in arguments, the log, the outputs or the
# environment of a child process. Runs on bash 3.2 or newer.
# shellcheck disable=SC2016 # jq programs, not shell variables
set -euo pipefail
export LC_ALL=C

action="${RELEASE_STORE_ACTION:-}"
token="${RELEASE_STORE_TOKEN:-}"
unset RELEASE_STORE_TOKEN
tag="${RELEASE_STORE_TAG:-}"
files="${RELEASE_STORE_FILES:-}"
repo="${GITHUB_REPOSITORY:-}"
api_url="${GITHUB_API_URL:-https://api.github.com}"
base="${api_url%/}/repos/$repo"

max_size=2147483648 # GitHub: every release file must be under 2 GiB
workflow_re='[A-Za-z0-9]+([._-][A-Za-z0-9]+)*'
tag_re="^(rc-[0-9a-f]{40}|ci-$workflow_re-[0-9]+)\$"
prefix_re="^(rc-|ci-$workflow_re-)\$"
# GitHub renames a file with other characters, or with a period at either end.
name_re='^[A-Za-z0-9_]([A-Za-z0-9._-]*[A-Za-z0-9_-])?$'

work=""     # temporary directory
http=""     # HTTP status of the last request, or "curl exit N"
draft_id="" # the draft this run created and has not published
need="read"   # the contents permission this action needs

# --- output ------------------------------------------------------------------

one_line() { # TEXT: as workflow command data, so it cannot start another command
  local text="${1//\%/%25}"
  text="${text//$'\r'/%0D}"
  printf '%s' "${text//$'\n'/%0A}"
}

note() { # KIND TEXT: an annotation and a line in the job summary
  local text
  text="$(one_line "release-store $action: $2")"
  printf '::%s title=release-store::%s\n' "$1" "$text"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then printf '    %s\n\n' "$text" >> "$GITHUB_STEP_SUMMARY"; fi
}

die() {
  note error "$1"
  exit 1
}

output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"; fi; }

# --- GitHub ------------------------------------------------------------------

request() { # METHOD URL [curl option ...]: sets http; the answer is $work/body, its headers $work/head
  local method="$1" url="$2"
  shift 2
  : > "$work/body"
  : > "$work/head"
  if [[ "$method" == GET ]]; then set -- --retry 3 "$@"; fi
  http="$(printf 'Authorization: Bearer %s\n' "$token" |
    curl --silent --globoff --request "$method" --header @- \
      --header 'X-GitHub-Api-Version: 2022-11-28' --connect-timeout 10 \
      --speed-limit 1 --speed-time 120 --dump-header "$work/head" \
      --output "$work/body" --write-out '%{http_code}' "$@" "$url")" || http="curl exit $?"
}

api() { # METHOD PATH-BELOW-THE-REPOSITORY [curl option ...]
  local method="$1" path="$2"
  shift 2
  request "$method" "$base$path" --header 'Accept: application/vnd.github+json' --max-time 60 "$@"
}

send() { # METHOD PATH: with $work/request as the JSON body
  api "$1" "$2" --header 'Content-Type: application/json' --data "@$work/request"
}

body() { jq -r "$@" "$work/body"; }

value() { # [JQ-OPTION ...] JQ-FILTER: what the last answer has there; false when that is nothing
  local found
  # jq 1.6 calls an empty answer a success even with -e, so look at the result.
  found="$(body -e "$@" 2> /dev/null)" && [[ -n "$found" ]] && printf '%s' "$found"
}

server_date() { # GitHub's clock: the Date header of the last answer
  sed -n 's/^[Dd][Aa][Tt][Ee]: *//p' "$work/head" | tr -d '\r' | tail -n 1
}

why() { # one line: the status, GitHub's own message, and what usually causes it
  local message hint=""
  if [[ "$http" == curl* ]]; then
    printf 'no complete answer from GitHub (%s)' "$http"
    return 0
  fi
  message="$(body '[.message, (.errors[]? | if type == "object" then (.message // .code) else . end)]
    | map(select(type == "string")) | join("; ")' 2> /dev/null || true)"
  if [[ "$http" == 429 ]] || { [[ "$http" == 403 ]] && grep -qi '^x-ratelimit-remaining: *0' "$work/head"; }; then
    hint="the token's rate limit is used up, run the job again later"
  elif [[ "$http" == 401 ]]; then
    hint="the token is not valid or has expired"
  elif [[ "$http" == 403 || "$http" == 404 ]]; then
    hint="the token may lack permission: this job needs 'permissions: contents: $need'"
  elif [[ "$http" == 2* ]]; then
    hint="the answer lacks what this step needs from it"
  fi
  printf 'HTTP %s%s%s' "$http" "${message:+: ${message:0:300}}" "${hint:+ ($hint)}"
}

collect() { # PATH WHAT: every page of a list, as one JSON array in $work/list
  local page=1
  : > "$work/pages"
  while :; do
    api GET "$1?per_page=100&page=$page"
    [[ "$http" == 200 ]] || die "cannot read $2: $(why)"
    [[ "$(value 'type == "array" and all(.[]; .id | type == "number")')" == true ]] ||
      die "cannot read $2: the answer is not a list of things with an id"
    cat "$work/body" >> "$work/pages"
    # Follow the header, not the page length: a page before the last can be short.
    grep -qi '^link:.*rel="next"' "$work/head" || break
    # Never go on with part of a list.
    ((page < 100)) || die "cannot read $2: there are more than 100 pages of 100, and part of a list is not used"
    page=$((page + 1))
  done
  jq -s 'add | unique_by(.id)' "$work/pages" > "$work/list"
}

find_release() { # sets release_id: the published release of $tag, empty when there is none
  release_id=""
  api GET "/releases/tags/$tag"
  case "$http" in
    200) release_id="$(value '.id | numbers')" || die "cannot look up the release $tag: $(why)" ;;
    404) ;;
    *) die "cannot look up the release $tag: $(why)" ;;
  esac
}

# --- files -------------------------------------------------------------------

sha_of() { # FILE
  if command -v sha256sum > /dev/null; then sha256sum < "$1"; else shasum -a 256 < "$1"; fi | cut -d ' ' -f 1
}

size_of() { wc -c < "$1" | tr -d ' '; }

set_sha() { # JSON-OBJECT NAME SHA256: the object with one more entry
  jq -cS --arg name "$2" --arg sha "$3" '.[$name] = $sha' <<< "$1"
}

download() { # ASSET-ID NAME SIZE: to $work/files/NAME; sets got
  # curl drops the Authorization header when GitHub redirects to its file host.
  request GET "$base/releases/assets/$1" --header 'Accept: application/octet-stream' \
    --location --proto-redir '=https'
  [[ "$http" == 200 ]] || die "cannot download $2 of $tag: $(why)"
  [[ "$(size_of "$work/body")" == "$3" ]] || die "the download of $2 of $tag is incomplete, run the job again"
  mv "$work/body" "$work/files/$2"
  got="$(sha_of "$work/files/$2")"
}

assets() { # RELEASE-ID: its files as "id name size sha256-or-none" lines in $work/assets
  collect "/releases/$1/assets" "the files of $tag"
  jq -e 'all(.[]; .state == "uploaded")' "$work/list" > /dev/null ||
    die "the release $tag has a file that was not uploaded completely"
  jq -e --arg name "$name_re" 'all(.[]; .name | test($name))' "$work/list" > /dev/null ||
    die "the release $tag has a file with a name put would not upload"
  jq -r '.[] | "\(.id) \(.name) \(.size) \(.digest // "none" | ltrimstr("sha256:"))"' "$work/list" > "$work/assets"
}

# --- put ---------------------------------------------------------------------

discard_draft() { # deletes this run's draft; looks first, so never a published release
  [[ -n "$draft_id" ]] || return 0
  api GET "/releases/$draft_id"
  if [[ "$http" == 404 ]]; then return 0; fi
  if [[ "$http" == 200 ]]; then
    if [[ "$(body .draft)" != true ]]; then return 0; fi
    api DELETE "/releases/$draft_id"
    if [[ "$http" == 204 ]]; then return 0; fi
  fi
  note warning "the unfinished draft $draft_id of $tag stays (get cannot see it, prune deletes it later): $(why)"
}

compare_published() { # right after find_release found one: the same files, or fail
  local id name size digest released='{}' differences
  [[ "$(body .prerelease)" == true ]] ||
    die "tag $tag already exists as a full release, not a prerelease; it was not changed"
  assets "$release_id"
  while read -r id name size digest; do
    if [[ "$digest" == none ]]; then
      download "$id" "$name" "$size"
      digest="$got"
    fi
    released="$(set_sha "$released" "$name" "$digest")"
  done < "$work/assets"
  differences="$(jq -rn --argjson was "$released" --argjson now "$sums" '
    [($was + $now | keys[]) as $n | if $was[$n] == $now[$n] then empty
      elif $was[$n] == null then "\($n) is not in the release"
      elif $now[$n] == null then "\($n) is only in the release"
      else "\($n) has sha256 \($now[$n]), the release has \($was[$n])" end] | join("; ")')"
  [[ -z "$differences" ]] || die "tag $tag already exists with other content; it was not changed: $differences"
}

put_done() { # HOW
  output tag "$tag"
  output sha256 "$sums"
  note notice "$tag $1: $sums"
}

put() {
  local path name size sha commit target now upload_url problem workflows visibility
  need="write"
  commit="${GITHUB_SHA:-}"
  if [[ "$tag" == rc-* ]]; then commit="${tag#rc-}"; fi
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "GITHUB_SHA is not a commit SHA"
  target="${RELEASE_STORE_TARGET:-}"
  [[ -z "$target" || "$target" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] ||
    die "target is not a commit or branch name: '$target'"

  # Every file is checked before the first request.
  sums='{}'
  : > "$work/uploads"
  while read -r path || [[ -n "$path" ]]; do
    if [[ -z "$path" ]]; then continue; fi
    [[ -f "$path" && -r "$path" ]] || die "$path is not a file this job can read (files takes paths, not patterns)"
    name="${path##*/}"
    [[ "$name" =~ $name_re ]] ||
      die "GitHub may rename '$name': start with a letter, digit or '_', then use only these, '.' and '-', with no '.' at the end"
    if jq -e --arg name "$name" 'has($name)' <<< "$sums" > /dev/null; then die "two files are named $name"; fi
    size="$(size_of "$path")"
    ((size > 0)) || die "$path is empty; an empty file cannot be stored"
    ((size < max_size)) ||
      die "$path has $size bytes; GitHub takes only files under 2 GiB ($max_size bytes), so split it"
    sha="$(sha_of "$path")"
    sums="$(set_sha "$sums" "$name" "$sha")"
    printf '%s %s %s %s\n' "$name" "$size" "$sha" "$path" >> "$work/uploads"
  done <<< "$files"
  [[ "$sums" != '{}' ]] || die "files is empty"

  api GET ""
  [[ "$http" == 200 ]] || die "cannot read the repository's visibility: $(why)"
  visibility="$(body .visibility)"
  now="$(server_date)"
  if [[ "$visibility" != private && "$visibility" != internal && "$allow_public" != true ]]; then
    die "this repository is $visibility: anyone could download the files. Set allow-public to true only if that is intended"
  fi

  api GET "/git/ref/tags/$tag"
  if [[ "$http" == 200 ]]; then
    if [[ -z "$target" && "$(body .object.sha)" != "$commit" ]]; then
      die "tag $tag already exists on $(body .object.sha), not on $commit; it was not changed"
    fi
  elif [[ "$http" != 404 ]]; then
    die "cannot look up the tag $tag: $(why)"
  fi
  target="${target:-$commit}"

  find_release
  if [[ -n "$release_id" ]]; then
    compare_published
    put_done "was already published with the same files"
    return 0
  fi

  # prune reads the first line of the body: a draft has no published_at, and
  # created_at is the date of the commit.
  now="$(jq -rn --arg now "$now" '$now | strptime("%a, %d %b %Y %H:%M:%S GMT") | mktime | todate' 2> /dev/null)" ||
    die "GitHub's answer has no readable Date header"
  jq -n --arg tag "$tag" --arg target "$target" --arg commit "$commit" --arg now "$now" \
    --arg run "${GITHUB_RUN_ID:-unknown}" --argjson sums "$sums" '
    {tag_name: $tag, target_commitish: $target, name: $tag, draft: true, prerelease: true, make_latest: "false",
     body: ("release-store created=\($now) run=\($run) commit=\($commit)\n\n"
       + ([$sums | to_entries[] | "    \(.value)  \(.key)\n"] | join("")))}' > "$work/request"
  workflows="GitHub answers 403 or 404 also when the workflow files of $target differ from the default branch's: set target to the default branch then"
  send POST /releases
  [[ "$http" == 201 ]] || die "cannot create the release $tag: $(why). $workflows"
  draft_id="$(value '.id | numbers')" ||
    die "cannot create the release $tag: $(why). An unfinished draft may stay; prune deletes it later"
  upload_url="$(body '.upload_url | sub("\\{.*$"; "")')"
  [[ "$upload_url" == https://* ]] || die "GitHub's upload address is not https"

  while read -r name size sha path; do
    request POST "$upload_url?name=$name" --header 'Accept: application/vnd.github+json' \
      --header 'Content-Type: application/octet-stream' --upload-file "$path"
    [[ "$http" == 201 ]] || die "cannot upload $name, so $tag was not published: $(why)"
    [[ "$(value --arg name "$name" --arg sha "sha256:$sha" --argjson size "$size" \
      '.name == $name and .size == $size and .state == "uploaded" and (.digest == null or .digest == $sha)')" == true ]] ||
      die "GitHub did not store $name as it was sent, so $tag was not published"
    if [[ "$(body .digest)" == null ]]; then
      download "$(body .id)" "$name" "$size"
      rm "$work/files/$name"
      [[ "$got" == "$sha" ]] || die "GitHub did not store $name as it was sent, so $tag was not published"
    fi
  done < "$work/uploads"

  jq -n --arg tag "$tag" --arg target "$target" \
    '{tag_name: $tag, target_commitish: $target, draft: false, prerelease: true, make_latest: "false"}' > "$work/request"
  send PATCH "/releases/$draft_id"
  if [[ "$http" != 200 ]]; then
    problem="cannot publish the release $tag: $(why). $workflows"
    # Another job may have published the tag first, or only the answer was lost.
    find_release
    [[ -n "$release_id" ]] || die "$problem"
    compare_published
    put_done "is published with the same files"
    return 0
  fi
  [[ "$(value '.draft == false and .prerelease == true')" == true ]] || die "GitHub did not publish $tag as a prerelease"
  draft_id=""
  put_done "published"
}

# --- get ---------------------------------------------------------------------

get() {
  local expected="${RELEASE_STORE_SHA256:-}" dest="${RELEASE_STORE_DEST:-.}"
  local wanted='[]' name line id size digest want placed=()
  if [[ -z "$expected" ]]; then
    [[ "$unverified" == true ]] ||
      die "sha256 is empty: pass put's output sha256, or set unverified to true to download without that check"
  else
    [[ "$unverified" != true ]] || die "sha256 and unverified exclude each other"
    expected="$(jq -cSe --arg name "$name_re" 'if type == "object" and length > 0 and all(to_entries[];
      (.key | test($name)) and (.value | type == "string" and test("^[0-9a-f]{64}$"))) then . else error("no") end' \
      <<< "$expected" 2> /dev/null)" && [[ -n "$expected" ]] ||
      die "sha256 must be a JSON object of file name to 64 lowercase hex digits, as put's output sha256"
    wanted="$(jq -c keys <<< "$expected")"
  fi
  if [[ -n "${files//[[:space:]]/}" ]]; then
    wanted='[]'
    while read -r name || [[ -n "$name" ]]; do
      if [[ -z "$name" ]]; then continue; fi
      if [[ -n "$expected" ]] && ! jq -e --arg name "$name" 'has($name)' <<< "$expected" > /dev/null; then
        die "sha256 has no entry for $name"
      fi
      wanted="$(jq -c --arg name "$name" '. + [$name] | unique' <<< "$wanted")"
    done <<< "$files"
  fi

  find_release
  [[ -n "$release_id" ]] ||
    die "there is no published release $tag: put has not finished, prune deleted it, or the token cannot see it. $(why)"
  body -e '.prerelease == true and .draft == false' > /dev/null ||
    die "$tag is not a prerelease, so it is not what put published; nothing was downloaded"
  assets "$release_id"
  if [[ "$wanted" == '[]' ]]; then wanted="$(jq -c 'map(.name)' "$work/list")"; fi
  [[ "$wanted" != '[]' ]] || die "the release $tag has no files"

  sums='{}'
  jq -r '.[]' <<< "$wanted" > "$work/wanted"
  while read -r name; do
    line="$(jq -r --arg name "$name" '.[] | select(.name == $name)
      | "\(.id) \(.size) \(.digest // "none" | ltrimstr("sha256:"))"' "$work/list")"
    [[ -n "$line" ]] || die "the release $tag has no file $name"
    [[ ! -e "$dest/$name" && ! -L "$dest/$name" ]] || die "$dest/$name already exists; it was not changed"
    read -r id size digest <<< "$line"
    want="$digest"
    if [[ -n "$expected" ]]; then want="$(jq -r --arg name "$name" '.[$name]' <<< "$expected")"; fi
    [[ "$want" != none ]] || die "GitHub reports no digest for $name, so the download cannot be checked at all: pass sha256"
    download "$id" "$name" "$size"
    [[ "$got" == "$want" ]] ||
      die "sha256 of $name in $tag does not match: expected $want, got $got. No file was kept"
    sums="$(set_sha "$sums" "$name" "$got")"
  done < "$work/wanted"

  mkdir -p -- "$dest" || die "cannot create $dest"
  while read -r name; do
    placed+=("$dest/$name")
    mv -- "$work/files/$name" "$dest/$name" || {
      rm -f -- "${placed[@]}"
      die "cannot write $dest/$name. No file was kept"
    }
  done < "$work/wanted"
  output tag "$tag"
  output sha256 "$sums"
  if [[ -n "$expected" ]]; then
    note notice "$tag, sha256 as expected: $sums"
  else
    note warning "$tag, not checked against an expected sha256: $sums"
  fi
}

# --- prune -------------------------------------------------------------------

expired() { # FILE: a release or a list; an "id tag kind since" line for each one prune may delete
  # What follows the prefix must be exactly a commit or a run id, so ci-soak-
  # does not match the workflow soak-long. A draft counts only when put made it.
  # The age is by GitHub's clock: a wrong runner clock would delete too early.
  jq -r --arg date "$(server_date)" --arg prefix "$prefix" --arg rest "$rest" --argjson days "$days" '
    ($date | strptime("%a, %d %b %Y %H:%M:%S GMT") | mktime) as $now
    | if type == "array" then .[] else . end
    | select(.prerelease == true)
    | select(.tag_name | startswith($prefix) and (.[($prefix | length):] | test($rest)))
    | (if .draft == false then .published_at
       else (.body // "" | capture("^release-store created=(?<at>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z) ") | .at)
       end) as $since
    | select($since != null and $now - ($since | fromdateiso8601) > $days * 86400)
    | "\(.id) \(.tag_name) \(if .draft then "draft" else "prerelease" end) \($since)"' "$1" 2> /dev/null
}

read_ref() { # sets ref: what the tag $tag points to, empty when there is none; false when that is unknown
  ref=""
  api GET "/git/ref/tags/$tag"
  if [[ "$http" == 404 ]]; then return 0; fi
  [[ "$http" == 200 ]] && ref="$(value '.object.sha | strings')"
}

delete_tag() { # SHA: the tag of the release just deleted, unless somebody used it again
  local kept="deleted the release $tag but kept its tag" unknown="so look at it by hand"
  read_ref || die "$kept: cannot look up the tag, $unknown: $(why)"
  if [[ -z "$ref" ]]; then return 0; fi
  if [[ "$ref" != "$1" ]]; then
    note warning "$kept: it points elsewhere now"
    return 0
  fi
  # Last, because a new release may well point to the same commit.
  api GET "/releases/tags/$tag"
  if [[ "$http" == 200 ]]; then
    note warning "$kept: another release uses it now"
    return 0
  fi
  [[ "$http" == 404 ]] || die "$kept: cannot look up a new release, $unknown: $(why)"
  api DELETE "/git/refs/tags/$tag"
  if [[ "$http" != 204 && "$http" != 404 ]] && ! grep -q 'Reference does not exist' "$work/body"; then
    die "deleted the release $tag but not its tag, which must be deleted by hand: $(why)"
  fi
}

prune() {
  local prefix="${RELEASE_STORE_PREFIX:-}" days="${RELEASE_STORE_DAYS:-}"
  local rest='^[0-9]+$' verb="to delete" id kind since again ref before found=0 deleted=0 pruned='[]'
  need="write"
  [[ "$prefix" =~ $prefix_re ]] || die "prefix must be rc- or ci-<workflow>-, got '$prefix'"
  [[ "$days" =~ ^[1-9][0-9]{0,3}$ ]] || die "days must be 1 to 9999, got '$days'"
  if [[ "$prefix" == rc- ]]; then rest='^[0-9a-f]{40}$'; fi
  if [[ "$dry_run" == true ]]; then verb="would delete"; fi

  collect /releases "the releases"
  expired "$work/list" > "$work/old" || die "cannot read the dates of the releases; nothing was deleted"

  while read -r id tag kind since; do
    found=$((found + 1))
    pruned="$(jq -c --arg tag "$tag" '. + [$tag] | unique' <<< "$pruned")"
    echo "release-store prune: $verb $tag, $kind since $since"
  done < "$work/old"
  if [[ "$dry_run" == true ]]; then
    output pruned "$pruned"
    note notice "dry run: would delete $found of $prefix* older than $days day(s)"
    return 0
  fi

  pruned='[]'
  while read -r id tag kind since; do
    before=""
    # A draft has no tag of its own: one with that name belongs to a published release.
    if [[ "$kind" == prerelease ]]; then
      read_ref || die "deleted $deleted of $found, then cannot look up the tag $tag: $(why)"
      before="$ref"
    fi
    # Somebody may have edited or republished it since the list was read.
    api GET "/releases/$id"
    if [[ "$http" == 404 ]]; then continue; fi
    [[ "$http" == 200 ]] || die "deleted $deleted of $found, then cannot read $tag: $(why)"
    again="$(expired "$work/body")" || die "deleted $deleted of $found, then cannot read the date of $tag"
    if [[ "$again" != "$id $tag $kind $since" ]]; then
      note warning "$tag changed after the list was read; it was not deleted"
      continue
    fi
    api DELETE "/releases/$id"
    [[ "$http" == 204 ]] || die "deleted $deleted of $found, then cannot delete the release $tag: $(why)"
    if [[ -n "$before" ]]; then delete_tag "$before"; fi
    deleted=$((deleted + 1))
    pruned="$(jq -c --arg tag "$tag" '. + [$tag] | unique' <<< "$pruned")"
    echo "release-store prune: deleted $tag, $kind since $since"
  done < "$work/old"
  output pruned "$pruned"
  note notice "deleted $deleted of $prefix* older than $days day(s)"
}

# --- main --------------------------------------------------------------------

cleanup() {
  local code=$?
  trap - EXIT
  set +e
  discard_draft
  rm -rf "$work"
  exit "$code"
}

flag() { # INPUT VALUE
  case "$2" in
    "" | true | false) ;;
    *) die "$1 must be true or false, got '$2'" ;;
  esac
}

case "$action" in
  put | get)
    [[ "$tag" =~ $tag_re ]] ||
      die "tag must be rc-<40-character commit SHA> or ci-<workflow>-<run id>, got '$tag'"
    ;;
  prune) ;;
  *) die "action must be put, get or prune" ;;
esac
allow_public="${RELEASE_STORE_ALLOW_PUBLIC:-}"
unverified="${RELEASE_STORE_UNVERIFIED:-}"
dry_run="${RELEASE_STORE_DRY_RUN:-}"
flag allow-public "$allow_public"
flag unverified "$unverified"
flag dry-run "$dry_run"
[[ -n "$token" ]] || die "token is empty"
[[ ! "$token" =~ [[:space:]] ]] || die "token contains white space"
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "GITHUB_REPOSITORY is not owner/name"
for tool in curl jq; do
  command -v "$tool" > /dev/null || die "this runner has no $tool"
done
command -v sha256sum > /dev/null || command -v shasum > /dev/null || die "this runner has no sha256sum or shasum"

work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/release-store.XXXXXX")"
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$work/files"
"$action"
