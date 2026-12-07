#!/usr/bin/env bats
# shellcheck disable=SC2154 # output and stderr are set by bats' run
# server/requests/{remove-check,remove}.sh and server/lib/removal.sh through the gateway, with the fake docker: the
# RemovalCheck, refusals (running, recovery, restored, not owned, absent), the fingerprint and a stale one, names with
# spaces, quotes and newlines (positron-remote's REMOVAL_SCRIPT run for real on a git checkout), and docker failures
# that must surface.

bats_require_minimum_version 1.5.0

setup() {
  load '../helpers/common'
  load '../helpers/gateway'
  setup_gateway
  export FNKC_LOG=stderr
  set_config --arg d "$BATS_TEST_TMPDIR/locks" --arg s "$BATS_TEST_TMPDIR/staging" \
    '.lockDir = $d | .imageStagingDir = $s | .allowedImages = ["ghcr.io/fnkc-stats/r-env"]
    | .requireProvenance = false'
  B=fnkcsh-alice-proj
  CID="$(printf 'c%.0s' {1..64})"
  NID="$(printf 'e%.0s' {1..64})"
  IMG="sha256:$(printf 'a%.0s' {1..64})"
  HEX="$(printf 'f%.0s' {1..64})"
  mkdir -p -- "$FAKE_DIR"/obj/{container,volume,network,image}
  : >"$FAKE_DIR/diff"
  : >"$FAKE_DIR/image-ids"
  fake_docker
}

set_config() {
  jq "$@" "$GW_CONFIG" >"$GW_CONFIG.new" && mv -- "$GW_CONFIG.new" "$GW_CONFIG"
}

# field <jq filter>: a field of the reply in $output, raw.
field() {
  jq -r "$1" <<<"$output"
}

# The fake docker: inspects from $FAKE_DIR/obj/<kind>/<name>, `volume ls` lists obj/volume, the helper (`run`) prints
# $FAKE_DIR/helper.out (or runs the real script on $FAKE_DIR/root, see real_checkout), diff and cp answer from
# $FAKE_DIR/diff and the path (plus $FAKE_DIR/salt), and every rm succeeds unless $FAKE_DIR/fail.<verb> exists.
fake_docker() {
  mkdir -p -- "$FAKE_DIR/docker"
  cat >"$FAKE_DIR/docker/run" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
o="$FAKE_DIR/obj"
inspect() { # inspect <kind> <names...>: the objects found; "No such object" and status 1 for any missing
  local kind="$1" n f rc=0
  local -a found=()
  shift
  for n in "$@"; do
    f="$o/$kind/${n//\//_}"
    if [[ -f "$f" ]]; then found+=("$f"); else
      echo "Error: No such object: $n" >&2
      rc=1
    fi
  done
  if ((${#found[@]})); then jq -cs . "${found[@]}"; else echo '[]'; fi
  exit "$rc"
}
fail_if() {
  [[ ! -e "$FAKE_DIR/fail.$1" ]] || {
    echo "Error: $2" >&2
    exit 1
  }
}
# helper: the read helper. With $FAKE_DIR/real, positron-remote's script itself runs on $FAKE_DIR/root, its paths
# moved there (through placeholders, since the root's own path may contain /tmp), and moved back in its output.
helper() {
  local a prev='' script='' sizes=0 r="$FAKE_DIR/root" out rc=0
  if [[ -e "$FAKE_DIR/helper.status" ]]; then
    cat -- "$FAKE_DIR/helper.err" >&2
    exit "$(<"$FAKE_DIR/helper.status")"
  fi
  if [[ ! -e "$FAKE_DIR/real" ]]; then
    cat -- "$FAKE_DIR/helper.out"
    exit 0
  fi
  for a in "$@"; do
    [[ "$prev" != -c ]] || script="$a"
    [[ "$a" != SIZES=1 ]] || sizes=1
    prev="$a"
  done
  script="${script//\/work/@W@}"
  script="${script//\/tmp/@T@}"
  script="${script//(\/v)/(@V@)}"
  script="${script//-d \/v ]/-d @V@ ]}"
  script="${script// \/v\/\*/ @V@/*}"
  script="${script//@W@/$r/work}"
  script="${script//@T@/$r/tmp}"
  script="${script//@V@/$r/v}"
  out="$(SIZES="$sizes" bash -c "$script")" || rc=$?
  printf '%s\n' "${out//"$r"/}"
  exit "$rc"
}
case "$1" in
  container | volume | network | image)
    case "${2-}" in
      inspect) inspect "$1" "${@:4}" ;;
      ls)
        if [[ "$1" == volume ]]; then ls -- "$o/volume"; else cat -- "$FAKE_DIR/image-ids"; fi
        exit 0
        ;;
      rm)
        fail_if "$1" "$1 is in use"
        exit 0
        ;;
    esac
    ;;
  ps) exit 0 ;;
  diff)
    fail_if diff 'diff failed'
    cat -- "$FAKE_DIR/diff"
    exit 0
    ;;
  cp)
    fail_if cp 'cp failed'
    printf 'tar of %s %s' "$3" "$(cat -- "$FAKE_DIR/salt" 2>/dev/null)"
    exit 0
    ;;
  rm)
    fail_if rm 'container is running'
    exit 0
    ;;
  run) helper "$@" ;;
esac
echo "fake docker: unexpected call: $*" >&2
exit 99
EOF
  chmod +x -- "$FAKE_DIR/docker/run"
}

container() { # container <running> [labels-json]
  jq -cn --arg id "$CID" --arg img "$IMG" --argjson r "$1" --argjson l "${2:-null}" '
    {Id: $id, Name: "/fnkcsh-alice-proj", Image: $img, State: {Running: $r},
     Config: {Labels: ($l // {"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "proj"})}}' \
    >"$FAKE_DIR/obj/container/$B"
}
volume() { # volume <name> [labels-json]
  jq -cn --arg n "$1" --argjson l "${2:-null}" \
    '{Name: $n, Labels: ($l // {"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "proj"})}' \
    >"$FAKE_DIR/obj/volume/$1"
}
network() {
  jq -cn --arg id "$NID" '{Id: $id, Name: "fnkcsh-alice-proj-net",
    Labels: {"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "proj"}}' \
    >"$FAKE_DIR/obj/network/$B-net"
}
# project: a stopped container with three volumes and its network, a checkout as the helper reports it.
project() {
  container false
  volume "$B-project"
  volume "$B-data"
  volume "$B-library"
  network
  helper_out
  printf '%s\n' 'C /home' 'C /home/analyst' 'A /home/analyst/notes.txt' 'A /home/analyst/.Rhistory' \
    'C /home/analyst/.cache' 'A /home/analyst/.cache/pip' 'A /home/analyst/my work' 'A /home/analyst/my work/a "b".R' \
    'C /usr' 'C /usr/lib' 'A /usr/lib/x.so' >"$FAKE_DIR/diff"
}
helper_out() { # helper_out [content hex]
  cat >"$FAKE_DIR/helper.out" <<EOF
@@fnkc:content
${1:-$HEX}  -
@@fnkc:sizes
120	/work
8	/v/$B-data
@@fnkc:branch
main
@@fnkc:remotes
x
@@fnkc:unpushed
1
abc1234 "quoted" subject
@@fnkc:tags
v1
@@fnkc:stash
stash@{0}: WIP on main
@@fnkc:status
 M R/analysis.R
?? "new\\nline.txt"
?? with space.csv
!! renv/library/
!! data/
?? .Rhistory
EOF
}

check() { # check: remove-check proj, must succeed; FP is its fingerprint
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 0
  FP="$(field .result.fingerprint)"
}

refute_removed() {
  refute grep -qE '^docker (rm|volume rm|network rm) ' "$FAKE_DIR/calls.log"
}

# --- remove-check ------------------------------------------------------------------------------------------------

@test "remove-check: the RemovalCheck of a stopped project" {
  project
  check
  [[ "$FP" =~ ^[0-9a-f]{64}$ ]]
  [[ "$(reply_field '.result | del(.fingerprint, .git)')" == "$(jq -cn '{project: "proj",
    container: "fnkcsh-alice-proj",
    volumes: [{name: "fnkcsh-alice-proj-data", holds: "Positron'"'"'s settings, state and history for this project", kib: 8},
      {name: "fnkcsh-alice-proj-library", holds: "the project'"'"'s R packages (renv cache)"},
      {name: "fnkcsh-alice-proj-project", holds: "the project folder ~/proj: the git checkout, data and results", kib: 120}],
    network: "fnkcsh-alice-proj-net", outside: ["my work/", "notes.txt"]}')" ]]
  [[ "$(reply_field '.result.git')" == "$(jq -cn '{unpushedCount: 1, unpushed: ["abc1234 \"quoted\" subject"],
    stashes: ["stash@{0}: WIP on main"], changed: [{code: " M", path: "R/analysis.R"}],
    untracked: ["\"new\\nline.txt\"", "with space.csv"], ignored: ["data/"], regenerable: ["renv/library/"],
    auxiliary: [".Rhistory"], branch: "main", noRemoteRefs: false, tags: ["v1"]}')" ]]
}

@test "remove-check: the helper reads the volumes read-only, without network, as the analyst" {
  project
  check
  local line
  line="$(fake_calls docker | grep '^docker run ')"
  for want in '--network none' '--read-only' '--cap-drop ALL' '--user 1000:1000' '--pids-limit 64' '--memory 512m' \
    "-v $B-project:/work:ro" "-v $B-data:/v/$B-data:ro" "-v $B-library:/v/$B-library:ro" '-e SIZES=1' \
    "--entrypoint bash -- $IMG -c"; do
    [[ "$line" == *" $want "* ]] || {
      echo "missing $want in $line" >&2
      return 1
    }
  done
  assert_called docker diff -- "$CID"
  assert_called docker cp -- "$CID:/home/analyst/my work/a \"b\".R" -
  assert_called docker cp -- "$CID:/usr/lib/x.so" -
  refute grep -qF "docker cp -- $CID:/usr/lib " "$FAKE_DIR/calls.log"
}

@test "remove-check: REMOVAL_SCRIPT is positron-remote's, unchanged" {
  run bash -c 'source "$FNKC_LIB/core.sh"; CFG_JSON={}; CFG_LOCK_DIR=/tmp; source "$FNKC_LIB/removal.sh"
    printf "%s" "$REMOVAL_SCRIPT" | sha256sum'
  assert_status 0
  [[ "$output" == "ee8ad1b2a4d8fa13a10b4640da2278badb76d1a1197ab3da9287ad36aae78975  -" ]]
}

@test "remove-check: a running project is refused before any helper" {
  project
  container true
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  [[ "$(field .error)" == 'proj is running: stop it first' ]]
  refute grep -q '^docker run ' "$FAKE_DIR/calls.log"
}

@test "remove-check: a recovery container is refused" {
  project
  jq -cn '{Id: "x", Name: "/fnkcsh.recovery.alice.proj",
    Config: {Labels: {"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "proj"}}}' \
    >"$FAKE_DIR/obj/container/fnkcsh.recovery.alice.proj"
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  assert_output_contains 'a recovery container fnkcsh.recovery.alice.proj exists'
  refute grep -q '^docker run ' "$FAKE_DIR/calls.log"
}

@test "remove-check: another user's container under the recovery name is refused, nothing is read" {
  project
  jq -cn '{Id: "x", Name: "/fnkcsh.recovery.alice.proj",
    Config: {Labels: {"fnkcsh.managed": "1", "fnkcsh.user": "bob", "fnkcsh.project": "proj"}}}' \
    >"$FAKE_DIR/obj/container/fnkcsh.recovery.alice.proj"
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  [[ "$(field .error)" == 'refusing container not owned by this user/project: fnkcsh.recovery.alice.proj' ]]
  refute grep -q '^docker run ' "$FAKE_DIR/calls.log"
}

@test "remove-check: a helper that times out surfaces" {
  project
  : >"$FAKE_DIR/helper.err"
  printf '124\n' >"$FAKE_DIR/helper.status"
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  [[ "$(field .error)" == "could not read the project's volumes: operation timed out" ]]
}

@test "remove-check: a restored-archive volume is refused before anything mounts it" {
  project
  volume "$B-data" '{"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "proj", "fnkcsh.restore": "x"}'
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  assert_output_contains "refusing volume $B-data: it holds a restored archive"
  refute grep -q '^docker run ' "$FAKE_DIR/calls.log"
}

@test "remove-check: objects under the project's names that are not the user's are refused" {
  project
  volume "$B-library" '{"fnkcsh.managed": "1", "fnkcsh.user": "bob", "fnkcsh.project": "proj"}'
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  assert_output_contains "refusing volume not owned by this user/project: $B-library"
  project
  container false '{"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "other"}'
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  assert_output_contains "refusing container not owned by this user/project: $B"
  refute grep -q '^docker run ' "$FAKE_DIR/calls.log"
}

@test "remove-check: another project's volumes are not this one's (a vs a.b)" {
  volume fnkcsh-alice-proj.b-project '{"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "proj.b"}'
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  [[ "$(field .error)" == 'there is no project proj on this host' ]]
}

@test "remove-check: hostile project names never reach docker" {
  local p
  for p in '../x' '-rf' 'a;b' 'a$(id)'; do
    run --separate-stderr gateway "agent remove-check $p"
    assert_status 1
  done
  run --separate-stderr gateway "agent remove proj ${HEX:0:63}"
  assert_status 1
  refute_called docker
}

@test "remove-check: a failing Docker helper keeps stderr in the journal" {
  project
  printf 'Error response from daemon: storage unavailable\n' >"$FAKE_DIR/helper.err"
  printf '125\n' >"$FAKE_DIR/helper.status"
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  [[ "$(field .error)" == "could not read the project's volumes: docker failed with exit code 125 (details in the server journal)" ]]
  [[ "$output$stderr" != *'storage unavailable'* ]]
  journal_lines | tail -1 | grep -qF 'docker: Error response from daemon: storage unavailable'
}

@test "remove-check: the Git diagnostic in the report is still available" {
  project
  printf '@@fnkc:content\n%s\n@@fnkc:error\nfatal: bad object\n@@fnkc:top\nfile\n' "$HEX" >"$FAKE_DIR/helper.out"
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 0
  [[ "$(field .result.git.error)" == 'fatal: bad object' ]]
}

@test "remove-check: output without a content hash refuses deletion" {
  project
  printf '@@fnkc:content\n@@fnkc:nogit\nfile\n' >"$FAKE_DIR/helper.out"
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  [[ "$(field .error)" == 'cannot fingerprint all project volumes; deletion is unavailable' ]]
}

@test "remove-check: a failing docker cp or diff surfaces, its stderr in the journal only" {
  project
  : >"$FAKE_DIR/fail.cp"
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  [[ "$(field .error)" == "cannot read the container's changes: docker failed with exit code 1 (details in the server journal)" ]]
  [[ "$output$stderr" != *'cp failed'* ]]
  journal_lines | tail -1 | grep -qF 'docker: Error: cp failed'
  rm -- "$FAKE_DIR/fail.cp"
  : >"$FAKE_DIR/fail.diff"
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  [[ "$(field .error)" == "cannot read the container's changes: docker failed with exit code 1 (details in the server journal)" ]]
  [[ "$output$stderr" != *'diff failed'* ]]
  journal_lines | tail -1 | grep -qF 'docker: Error: diff failed'
}

@test "remove-check: docker diff output over 8 MiB refuses the whole inspection, nothing is read or removed" {
  project
  {
    printf 'A /home/analyst/a\n'
    head -c 9437184 /dev/zero | tr '\0' 'x'
  } >"$FAKE_DIR/diff"
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  [[ "$(field .error)" == "cannot read the container's changes: docker diff output exceeded 8388608 bytes; deletion is unavailable" ]]
  [[ "$(field 'has("result")')" == false ]]
  refute grep -q '^docker cp ' "$FAKE_DIR/calls.log"
  refute_removed
  run --separate-stderr gateway "agent remove proj $HEX"
  assert_status 1
  [[ "$(field .error)" == "cannot read the container's changes: docker diff output exceeded 8388608 bytes; deletion is unavailable" ]]
  refute_removed
}

# fake_timeout: a timeout on the gateway's PATH that logs "<secs> <argv after it>" of each docker cp to
# $FAKE_DIR/timeout.log; with $FAKE_DIR/cp.slow the first cp sleeps 2 s, with $FAKE_DIR/cp.expire every cp ends with
# the status written there (as timeout does past its deadline); otherwise the real timeout runs.
fake_timeout() {
  local real
  real="$(PATH=/usr/bin:/bin command -v timeout)"
  {
    printf '#!/bin/bash\nexport FAKE_DIR=%q\nreal=%q\n' "$FAKE_DIR" "$real"
    cat <<'EOF'
if [[ "$1 $2 $3 $5 $6" == '-k 5 -- docker cp' ]]; then
  printf '%s\n' "$4 ${*:5}" >>"$FAKE_DIR/timeout.log"
  if [[ -e "$FAKE_DIR/cp.slow" ]]; then
    rm -- "$FAKE_DIR/cp.slow"
    sleep 2
  fi
  [[ ! -e "$FAKE_DIR/cp.expire" ]] || exit "$(<"$FAKE_DIR/cp.expire")"
fi
exec "$real" "$@"
EOF
  } >"$BATS_TEST_TMPDIR/gw-bin/timeout"
  chmod +x -- "$BATS_TEST_TMPDIR/gw-bin/timeout"
}

@test "remove-check: all docker cp of the writable layer share one 600 s budget" {
  project
  fake_timeout
  : >"$FAKE_DIR/cp.slow"
  check
  [[ "$(wc -l <"$FAKE_DIR/timeout.log")" -eq 5 ]]
  [[ "$(head -1 -- "$FAKE_DIR/timeout.log")" == "600 docker cp -- $CID:/home/analyst/.Rhistory -" ]]
  local secs
  secs="$(tail -1 -- "$FAKE_DIR/timeout.log")"
  secs="${secs%% *}"
  ((secs > 0 && secs <= 598))
}

@test "remove-check: docker cp past the budget refuses the whole inspection, nothing is removed" {
  project
  fake_timeout
  local status want
  want="cannot read the container's changes: copying its changed files took longer than 600 s; deletion is unavailable"
  for status in 124 137; do
    printf '%s' "$status" >"$FAKE_DIR/cp.expire"
    : >"$FAKE_DIR/timeout.log"
    run --separate-stderr gateway 'agent remove-check proj'
    assert_status 1
    [[ "$(field .error)" == "$want" ]]
    [[ "$(field 'has("result")')" == false ]]
    [[ "$(wc -l <"$FAKE_DIR/timeout.log")" -eq 1 ]]
    run --separate-stderr gateway "agent remove proj $HEX"
    assert_status 1
    [[ "$(field .error)" == "$want" ]]
    refute_removed
  done
}

@test "remove-check: docker diff output of exactly 8 MiB is read whole" {
  project
  {
    printf 'D /'
    head -c $((8388608 - 4)) /dev/zero | tr '\0' 'x'
    printf '\n'
  } >"$FAKE_DIR/diff"
  [[ "$(stat -c '%s' -- "$FAKE_DIR/diff")" == 8388608 ]]
  check
  [[ "$FP" =~ ^[0-9a-f]{64}$ ]]
}

@test "remove-check: volumes without a container are read with the newest trusted environment image" {
  volume "$B-project"
  helper_out
  local pin="ghcr.io/fnkc-stats/r-env@sha256:$HEX" id
  id="sha256:$(printf 'b%.0s' {1..64})"
  printf '%s\n' "$id" >"$FAKE_DIR/image-ids"
  jq -cn --arg id "$id" --arg p "$pin" '{Id: $id, Created: "2026-01-01", RepoDigests: [$p], RepoTags: []}' |
    tee "$FAKE_DIR/obj/image/$id" >"$FAKE_DIR/obj/image/${pin//\//_}"
  check
  fake_calls docker | grep -qF -- "--entrypoint bash -- $id -c"
  [[ "$(reply_field '.result | has("container") or has("network")')" == false ]]
  refute grep -q '^docker diff ' "$FAKE_DIR/calls.log"
}

@test "remove-check: with requireProvenance only a marked container's image or a verified trusted image reads" {
  project
  local pin="ghcr.io/fnkc-stats/r-env@sha256:$HEX" id verified="$BATS_TEST_TMPDIR/verified" policy
  policy='fnkc-stats/positron-remote|.github/workflows/positron.yml|refs/heads/main'
  set_config --arg v "$verified" '.requireProvenance = true | .verifiedDir = $v'
  mkdir -p -- "$verified"
  id="sha256:$(printf 'b%.0s' {1..64})"
  printf '%s\n' "$id" >"$FAKE_DIR/image-ids"
  jq -cn --arg id "$id" --arg p "$pin" '{Id: $id, Created: "2026-01-01", RepoDigests: [$p], RepoTags: []}' |
    tee "$FAKE_DIR/obj/image/$id" >"$FAKE_DIR/obj/image/${pin//\//_}"
  # the container has no mark and the trusted image was never verified here: nothing mounts the volumes
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  [[ "$(field .error)" == 'cannot fingerprint all project volumes; deletion is unavailable' ]]
  refute grep -q '^docker run ' "$FAKE_DIR/calls.log"
  # verified: it reads them
  printf '%s' "$policy" >"$verified/$HEX"
  check
  fake_calls docker | grep -qF -- "--entrypoint bash -- $id -c"
  # the container's current mark: its own image reads them
  rm -f -- "$verified/$HEX"
  : >"$FAKE_DIR/calls.log"
  jq -c --arg pin "$pin" '.Config.Env = ["FNKC_IMAGE_DIGEST=" + $pin]
    | .Config.Labels["fnkcsh.provenance"] = $pin + "|fnkc-stats/positron-remote|.github/workflows/positron.yml"' \
    "$FAKE_DIR/obj/container/$B" >"$FAKE_DIR/container.json"
  mv -- "$FAKE_DIR/container.json" "$FAKE_DIR/obj/container/$B"
  check
  fake_calls docker | grep -qF -- "--entrypoint bash -- $IMG -c"
}

@test "remove-check: volumes without any trusted image cannot be fingerprinted" {
  volume "$B-project"
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  [[ "$(field .error)" == 'cannot fingerprint all project volumes; deletion is unavailable' ]]
  refute grep -q '^docker run ' "$FAKE_DIR/calls.log"
}

# REMOVAL_SCRIPT itself on a real checkout with hostile file names (needs git and GNU tar: the Linux test container).
@test "remove-check: names with spaces, quotes and newlines in a real checkout" {
  tar --sort=name -cf /dev/null /dev/null 2>/dev/null || skip 'needs GNU tar'
  command -v git >/dev/null || skip 'needs git'
  project
  real_checkout
  check
  # git status quotes such names (C-style, as in positron-remote); they reach the client as git printed them.
  [[ "$(reply_field '.result.git.untracked | sort')" == '["\"new\\nline.txt\"","\"quo\\\"te.R\"","\"with space.csv\""]' ]]
  [[ "$(reply_field '.result.git.changed')" == '[{"code":" M","path":"\"tracked file.R\""}]' ]]
  [[ "$(reply_field '.result.git.ignored')" == '["\"out put/\""]' ]]
  [[ "$(reply_field '.result.git | [.unpushedCount, .branch, .noRemoteRefs]')" == '[1,"main",false]' ]]
  [[ "$(reply_field '.result.volumes[] | select(.name == "fnkcsh-alice-proj-project") | .kib > 0')" == true ]]
  # The same files give the same fingerprint; a byte more in a hostile name gives another.
  local first="$FP"
  check
  [[ "$FP" == "$first" ]]
  printf 'x' >>"$FAKE_DIR/root/work/new"$'\n'"line.txt"
  check
  [[ "$FP" != "$first" ]]
}

# real_checkout: $FAKE_DIR/root/work, a git checkout with one pushed and one unpushed commit, a changed tracked file,
# untracked files with a space, a quote and a newline in their names, an ignored folder; the helper runs the script.
real_checkout() {
  local w="$FAKE_DIR/root/work"
  mkdir -p -- "$w" "$FAKE_DIR/root/v/$B-data" "$FAKE_DIR/root/tmp"
  git -C "$w" init -q -b main
  printf 'out put/\n' >"$w/.gitignore"
  printf 'a\n' >"$w/tracked file.R"
  git -C "$w" add -A
  git -C "$w" -c user.name=t -c user.email=t@example.invalid commit -qm first
  git -C "$w" update-ref refs/remotes/origin/main HEAD
  git -C "$w" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m second
  printf 'b\n' >>"$w/tracked file.R"
  : >"$w/with space.csv"
  : >"$w/quo\"te.R"
  : >"$w/new"$'\n'"line.txt"
  mkdir -p -- "$w/out put"
  : >"$w/out put/result.rds"
  : >"$FAKE_DIR/real"
}

# --- remove -----------------------------------------------------------------------------------------------------

@test "remove: deletes the container, volumes and network by their inspected IDs" {
  project
  check
  run --separate-stderr gateway "agent remove proj $FP"
  assert_status 0
  [[ "$(reply_field .result)" == "$(jq -cn --arg b "$B" \
    '{removed: [$b, "\($b)-data", "\($b)-library", "\($b)-project", "\($b)-net"]}')" ]]
  assert_called docker rm -- "$CID"
  assert_called docker volume rm -- "$B-data"
  assert_called docker network rm -- "$NID"
  refute grep -qE '^docker (rm|volume rm|network rm) .*(-f|--force)' "$FAKE_DIR/calls.log"
}

@test "remove: a stale fingerprint (volumes changed) deletes nothing" {
  project
  check
  helper_out "$(printf '0%.0s' {1..64})"
  run --separate-stderr gateway "agent remove proj $FP"
  assert_status 1
  [[ "$(field .error)" == 'proj changed since it was checked: check it again before deleting' ]]
  refute_removed
}

@test "remove: a stale fingerprint (the container's writable layer changed) deletes nothing" {
  project
  check
  printf 'changed' >"$FAKE_DIR/salt"
  run --separate-stderr gateway "agent remove proj $FP"
  assert_status 1
  assert_output_contains 'proj changed since it was checked'
  refute_removed
}

@test "remove: a volume added since (a new extensions volume) is a stale fingerprint" {
  project
  check
  volume "fnkcsh-ext-alice-proj-x64-0123456789ab"
  run --separate-stderr gateway "agent remove proj $FP"
  assert_status 1
  assert_output_contains 'proj changed since it was checked'
  refute_removed
}

# stale [labels-json] [running]: the stopped predecessor of a ready replacement under the stale name (replace.sh).
STALE=fnkcsh.stale.alice.proj
stale() {
  jq -cn --arg id "$(printf '5%.0s' {1..64})" --arg n "/$STALE" --argjson l "${1:-null}" --argjson r "${2:-false}" '
    {Id: $id, Name: $n, Image: "sha256:\("b" * 64)", State: {Running: $r},
     Config: {Labels: ($l // {"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "proj"})}}' \
    >"$FAKE_DIR/obj/container/$STALE"
}

@test "remove: a stale container is no refusal, is in the fingerprint and is deleted first, without force" {
  project
  stale
  check
  [[ "$(field '.result | has("stale")')" == false ]]
  run --separate-stderr gateway "agent remove proj $FP"
  assert_status 0
  [[ "$(reply_field .result.removed)" == "$(jq -cn --arg b "$B" --arg s "$STALE" \
    '[$s, $b, "\($b)-data", "\($b)-library", "\($b)-project", "\($b)-net"]')" ]]
  assert_called docker rm -- "$(printf '5%.0s' {1..64})"
  refute grep -qE '^docker (rm|volume rm|network rm) .*(-f|--force)' "$FAKE_DIR/calls.log"
  # One that appeared since the check changes the fingerprint.
  rm -f -- "$FAKE_DIR/obj/container/$STALE"
  check
  stale
  : >"$FAKE_DIR/calls.log"
  run --separate-stderr gateway "agent remove proj $FP"
  assert_status 1
  assert_output_contains 'proj changed since it was checked'
  refute_removed
}

@test "remove: a stale container alone is still a project to delete" {
  stale
  check
  run --separate-stderr gateway "agent remove proj $FP"
  assert_status 0
  [[ "$(reply_field .result.removed)" == "[\"$STALE\"]" ]]
}

@test "remove-check: a stale container of another user, or running, is refused and nothing is read" {
  project
  stale '{"fnkcsh.managed": "1", "fnkcsh.user": "bob", "fnkcsh.project": "proj"}'
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  [[ "$(field .error)" == "refusing container not owned by this user/project: $STALE" ]]
  refute grep -q '^docker run ' "$FAKE_DIR/calls.log"
  stale '' true
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  [[ "$(field .error)" == "the replaced container $STALE is running; ask the administrator to inspect it" ]]
}

@test "remove: a recovery container created since is refused" {
  project
  check
  jq -cn '{Id: "x", Name: "/fnkcsh.recovery.alice.proj",
    Config: {Labels: {"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "proj"}}}' \
    >"$FAKE_DIR/obj/container/fnkcsh.recovery.alice.proj"
  run --separate-stderr gateway "agent remove proj $FP"
  assert_status 1
  assert_output_contains 'a recovery container fnkcsh.recovery.alice.proj exists'
  refute_removed
}

@test "remove: a project started since is refused, never forced" {
  project
  check
  container true
  run --separate-stderr gateway "agent remove proj $FP"
  assert_status 1
  [[ "$(field .error)" == 'proj is running: stop it first' ]]
  refute_removed
}

@test "remove: a failing docker volume rm surfaces and stops the removal" {
  project
  check
  : >"$FAKE_DIR/fail.volume"
  run --separate-stderr gateway "agent remove proj $FP"
  assert_status 1
  [[ "$(field .error)" == "cannot delete $B-data: docker failed with exit code 1 (details in the server journal); deleted before: $B" ]]
  [[ "$output$stderr" != *'volume is in use'* ]]
  journal_lines | tail -1 | grep -qF 'docker: Error: volume is in use'
  assert_called docker rm -- "$CID"
  refute grep -q '^docker network rm ' "$FAKE_DIR/calls.log"
}

@test "remove: a failing docker network rm names everything deleted before it" {
  project
  check
  : >"$FAKE_DIR/fail.network"
  run --separate-stderr gateway "agent remove proj $FP"
  assert_status 1
  [[ "$(field .error)" == "cannot delete $B-net: docker failed with exit code 1 (details in the server journal); deleted before: $B, $B-data, $B-library, $B-project" ]]
}

@test "remove: a network-only retry deletes just the checked network" {
  network
  check
  [[ "$FP" =~ ^[0-9a-f]{64}$ ]]
  [[ "$(reply_field '.result | del(.fingerprint)')" == "$(jq -cn --arg net "$B-net" '{project: "proj", volumes: [], network: $net, outside: []}')" ]]
  run --separate-stderr gateway "agent remove proj $FP"
  assert_status 0
  [[ "$(reply_field .result)" == "$(jq -cn --arg net "$B-net" '{removed: [$net]}')" ]]
  assert_called docker network rm -- "$NID"
  refute grep -qE '^docker (rm|volume rm|image|run|diff|cp) ' "$FAKE_DIR/calls.log"
}

@test "remove: a replacement network invalidates the network-only fingerprint" {
  network
  check
  NID="$(printf 'd%.0s' {1..64})"
  network
  run --separate-stderr gateway "agent remove proj $FP"
  assert_status 1
  [[ "$(field .error)" == 'proj changed since it was checked: check it again before deleting' ]]
  refute_removed
}

@test "remove-check: a network-only remainder must have the caller's labels and expected name" {
  network
  local net="$FAKE_DIR/obj/network/$B-net" original
  original="$(<"$net")"
  jq '.Labels["fnkcsh.user"] = "bob"' <<<"$original" >"$net"
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  [[ "$(field .error)" == "refusing network not owned by this user/project: $B-net" ]]

  jq '.Name += ".other"' <<<"$original" >"$net"
  run --separate-stderr gateway 'agent remove-check proj'
  assert_status 1
  [[ "$(field .error)" == "refusing network not owned by this user/project: $B-net" ]]
  refute_removed
}

@test "ping: advertises content-removal-v1" {
  run --separate-stderr gateway 'agent ping'
  assert_status 0
  [[ "$(reply_field '.result.capabilities | index("content-removal-v1") != null')" == true ]]
}

# --- outsideProject ------------------------------------------------------------------------------------------------

@test "removal_outside: generated home entries are left out, the user's own are listed by top-level name" {
  run bash -c 'source "$FNKC_LIB/core.sh"; CFG_JSON={}; CFG_LOCK_DIR=/tmp; source "$FNKC_LIB/removal.sh"
    removal_outside proj' <<'EOF'
C /home/analyst
C /home/analyst/.ssh
A /home/analyst/.ssh/authorized_keys
A /home/analyst/.ssh/id_ed25519
A /home/analyst/.fnkc-init-proj.lock
A /home/analyst/.positron-server/data/x
A /home/analyst/proj/file
C /home/analyst/.bashrc
A /home/analyst/.mywork
C /home/analyst/.local
C /home/analyst/.local/share
A /home/analyst/.local/share/jupyter/runtime/k.json
A /home/analyst/.local/share/other
A /home/analyst/.cache/pip/x
A /home/analyst/.Rhistory
A /tmp/x
EOF
  assert_status 0
  [[ "$output" == '[".bashrc",".local/",".mywork",".ssh/"]' ]]
}

@test "removal_outside: a changed top-level file is work; a directory changed only through its children is not" {
  run bash -c 'source "$FNKC_LIB/core.sh"; CFG_JSON={}; CFG_LOCK_DIR=/tmp; source "$FNKC_LIB/removal.sh"
    removal_outside proj' <<'EOF2'
C /home/analyst
C /home/analyst/.profile
C /home/analyst/.config
D /home/analyst/.config/stale
C /home/analyst/.R
A /home/analyst/.R/.fnkc-x
C /home/analyst/.ipython
A /home/analyst/.ipython/profile_default/history.sqlite
C /home/analyst/.Rprofile/
C /home/analyst/.cache
A /home/analyst/.cache/pip/x
C /home/analyst/.bash_history
C /home/analyst/proj
EOF2
  assert_status 0
  [[ "$output" == '[".R/",".Rprofile",".profile"]' ]]
}

# --- parser ------------------------------------------------------------------------------------------------------

parse() {
  bash -c 'source "$FNKC_LIB/core.sh"; CFG_JSON={}; CFG_LOCK_DIR=/tmp; source "$FNKC_LIB/removal.sh"; removal_parse'
}

@test "removal_parse: a garbled unpushed count is an error, never nothing unpushed" {
  run parse <<<$'@@fnkc:content\n'"$HEX"$'  -\n@@fnkc:unpushed\nfatal: x\n@@fnkc:status\n'
  assert_status 0
  [[ "$(jq -c '.git | [.error, .unpushedCount, .content]' <<<"$output")" == '["could not verify that Gitea has all local commits",0,null]' ]]
  [[ "$(jq -r .content <<<"$output")" == "$HEX" ]]
}

@test "removal_parse: no checkout and a git failure list the top level" {
  run parse <<<$'@@fnkc:content\nshort\n@@fnkc:nogit\na b\n"q"\n'
  assert_status 0
  [[ "$output" == '{"sizes":{},"git":{"unpushedCount":0,"unpushed":[],"stashes":[],"changed":[],"untracked":[],"ignored":[],"regenerable":[],"auxiliary":[],"missing":true,"topLevel":["a b","\"q\""]}}' ]]
  run parse <<<$'@@fnkc:error\n  fatal: bad object  \n@@fnkc:top\nx/\n'
  [[ "$(jq -c '.git | [.error, .topLevel]' <<<"$output")" == '["fatal: bad object",["x/"]]' ]]
}
