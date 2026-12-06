#!/usr/bin/env bats
# shellcheck disable=SC2154 # output is set by bats' run
# server/requests/checkout.sh and server/lib/checkout.sh through the gateway, with the fake docker: the CheckoutState
# (none, present, unknown with its reason), the image the checkout is read with (the container's, the recovery
# container's, the newest trusted environment image, never an untrusted tag), the read helper's options, refusals
# (restored-archive volume, a volume or container that is not the user's), hostile helper output, failures and
# timeouts injected through the fake docker, the 5 s project lock, and positron-remote's CHECKOUT_SCRIPT itself run
# on real folders (a git checkout, a ready initialization, symlinks, oversized files).

bats_require_minimum_version 1.5.0

setup() {
  load '../helpers/common'
  load '../helpers/gateway'
  setup_gateway
  export FNKC_LOG=stderr
  LOCKS="$BATS_TEST_TMPDIR/locks"
  set_config --arg d "$LOCKS" --arg s "$BATS_TEST_TMPDIR/staging" \
    '.lockDir = $d | .imageStagingDir = $s | .allowedImages = ["ghcr.io/fnkc-stats/r-env"]
    | .requireProvenance = false'
  B=fnkcsh-alice-proj
  CID="$(printf 'c%.0s' {1..64})"
  IMG="sha256:$(printf 'a%.0s' {1..64})"
  TID="sha256:$(printf 'b%.0s' {1..64})"
  PIN="ghcr.io/fnkc-stats/r-env@sha256:$(printf 'd%.0s' {1..64})"
  NEWPIN="ghcr.io/fnkc-stats/r-env@sha256:$(printf 'e%.0s' {1..64})"
  REPOSITORY=ssh://git@git.example.org/team/proj.git
  REV="$(printf '1%.0s' {1..40})"
  mkdir -p -- "$FAKE_DIR"/obj/{container,volume,image}
  : >"$FAKE_DIR/image-ids"
  fake_docker
}

set_config() {
  jq "$@" "$GW_CONFIG" >"$GW_CONFIG.new" && mv -- "$GW_CONFIG.new" "$GW_CONFIG"
}

# The fake docker: inspects from $FAKE_DIR/obj/<kind>/<name> ("/" as "_"), `image ls` lists $FAKE_DIR/image-ids,
# `volume inspect` fails with $FAKE_DIR/fail.volume, and the read helper (`run`) prints $FAKE_DIR/helper.out, fails
# with helper.status and helper.err, or (with $FAKE_DIR/real) runs the real script on $FAKE_DIR/root as /work.
fake_docker() {
  mkdir -p -- "$FAKE_DIR/docker"
  cat >"$FAKE_DIR/docker/run" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
o="$FAKE_DIR/obj"
inspect() {
  local kind="$1" n f rc=0
  local -a found=()
  shift
  for n in "$@"; do
    f="$o/$kind/${n//\//_}"
    if [[ -f "$f" ]]; then found+=("$f"); else
      echo "Error: No such $kind: $n" >&2
      rc=1
    fi
  done
  if ((${#found[@]})); then jq -cs . "${found[@]}"; else echo '[]'; fi
  exit "$rc"
}
helper() {
  local a prev='' script=''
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
    prev="$a"
  done
  script="${script//\/work/$FAKE_DIR/root}"
  [[ ! -f "$FAKE_DIR/helper.err" ]] || cat -- "$FAKE_DIR/helper.err" >&2
  exec sh -c "$script"
}
case "$1" in
  container | image)
    case "${2-}" in
      inspect) inspect "$1" "${@:4}" ;;
      ls)
        cat -- "$FAKE_DIR/image-ids"
        exit 0
        ;;
    esac
    ;;
  volume)
    if [[ -e "$FAKE_DIR/fail.volume" ]]; then
      echo 'Error response from daemon: the daemon is down' >&2
      exit 1
    fi
    inspect volume "${@:4}"
    ;;
  ps) exit 0 ;;
  rm) exit 0 ;;
  run) helper "$@" ;;
esac
echo "fake docker: unexpected call: $*" >&2
exit 99
EOF
  chmod +x -- "$FAKE_DIR/docker/run"
}

# container [running] [name] [labels-json]: the project's container (or another name), created from $IMG.
container() {
  local name="${2:-$B}"
  jq -cn --arg id "$CID" --arg img "$IMG" --arg n "/$name" --argjson r "${1:-false}" --argjson l "${3:-null}" \
    --arg repo "$REPOSITORY" '
    {Id: $id, Name: $n, Image: $img, State: {Running: $r},
     Config: {Labels: ($l // {"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "proj",
       "fnkcsh.repository": $repo})}}' >"$FAKE_DIR/obj/container/$name"
}
# volume [labels-json]: the project volume.
volume() {
  jq -cn --arg n "$B-project" --argjson l "${1:-null}" \
    '{Name: $n, Labels: ($l // {"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "proj"})}' \
    >"$FAKE_DIR/obj/volume/$B-project"
}
# trusted <id> <pin> [created]: an environment image pulled by its digest (image_on_host: ready).
trusted() {
  printf '%s\n' "$1" >>"$FAKE_DIR/image-ids"
  jq -cn --arg id "$1" --arg p "$2" --arg c "${3:-2026-01-01}" '{Id: $id, Created: $c, RepoDigests: [$p], RepoTags: []}' |
    tee "$FAKE_DIR/obj/image/$1" >"$FAKE_DIR/obj/image/${2//\//_}"
}
# helper_out <origin> <head> <manifest>: what the read helper prints.
helper_out() {
  printf '%s\n%s\n%s\n' "$1" "$2" "$3" >"$FAKE_DIR/helper.out"
}
# helper_fails <status> <stderr>
helper_fails() {
  printf '%s' "$1" >"$FAKE_DIR/helper.status"
  printf '%s\n' "$2" >"$FAKE_DIR/helper.err"
}

query() {
  run --separate-stderr gateway 'agent checkout proj'
  assert_status 0
}

result() {
  reply_field .result
}

reason() {
  jq -r '.result.reason' <<<"$output"
}

refute_read() {
  refute grep -q '^docker run ' "$FAKE_DIR/calls.log"
}

# --- states ---------------------------------------------------------------------------------------------------

@test "checkout: nothing on the host is none, without any image or helper" {
  query
  [[ "$(result)" == '{"checkout":"none"}' ]]
  refute_read
}

@test "checkout: a volume but no image to read it with is unknown" {
  volume
  query
  [[ "$(result)" == '{"checkout":"unknown","reason":"this host has no environment image to read the checkout with"}' ]]
  refute_read
  # A failing docker is no proof that there is no volume.
  rm -f -- "$FAKE_DIR/obj/volume/$B-project"
  : >"$FAKE_DIR/fail.volume"
  query
  [[ "$(reply_field .result.checkout)" == '"unknown"' ]]
}

@test "checkout: a stopped container's checkout is read with its image ID, read-only, without network" {
  container false
  volume
  helper_out "$REPOSITORY" "$REV" "{\"image\": \"$NEWPIN\"}"
  query
  [[ "$(result)" == "$(jq -cn --arg r "$REPOSITORY" --arg v "$REV" --arg i "$NEWPIN" \
    '{container: {repository: $r, running: false}, checkout: "present", repository: $r, revision: $v, image: $i}')" ]]
  local read
  read="$(grep '^docker run ' "$FAKE_DIR/calls.log")"
  [[ "$read" == "docker run --rm --name fnkcsh.read.alice.proj."* ]]
  local opt
  for opt in ' --network none ' ' --read-only ' ' --cap-drop ALL ' ' --security-opt no-new-privileges ' \
    ' --user 1000:1000 ' ' --pids-limit 64 ' ' --memory 256m ' " -v $B-project:/work:ro " " --entrypoint sh -- $IMG -c "; do
    [[ "$read" == *"$opt"* ]] || {
      echo "missing $opt in: $read" >&2
      return 1
    }
  done
  # Under the project lock.
  [[ -f "$LOCKS/project-alice-proj.kernel" ]]
}

@test "checkout: a running container without a repository label, and a recovery container, are reported" {
  container true '' '{"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "proj"}'
  volume
  helper_out "$REPOSITORY" "$REV" "{\"image\": \"$PIN\"}"
  query
  [[ "$(reply_field '.result.container')" == '{"running":true}' ]]
  rm -f -- "$FAKE_DIR/obj/container/$B"
  container false fnkcsh.recovery.alice.proj
  query
  [[ "$(reply_field '[.result.container.running, .result.checkout]')" == '[false,"present"]' ]]
  grep '^docker run ' "$FAKE_DIR/calls.log" | tail -n 1 | grep -qF -- "-- $IMG -c "
}

@test "checkout: no volume is none, an empty checkout (helper exit 44) is none" {
  container false
  query
  [[ "$(reply_field .result.checkout)" == '"none"' ]]
  refute_read
  volume
  helper_fails 44 ''
  query
  [[ "$(result)" == "$(jq -cn --arg r "$REPOSITORY" '{container: {repository: $r, running: false}, checkout: "none"}')" ]]
}

@test "checkout: without a container the newest trusted environment image reads it, never an untrusted tag" {
  volume
  helper_out "$REPOSITORY" "$REV" "{\"image\": \"$PIN\"}"
  # An uploaded tag without a record: not trusted.
  local tag
  tag="fnkcsh.local/ghcr.io/fnkc-stats/r-env:sha256-$(printf 'f%.0s' {1..64})"
  printf '%s\n' "$IMG" >>"$FAKE_DIR/image-ids"
  jq -cn --arg id "$IMG" --arg t "$tag" '{Id: $id, Created: "2026-09-01", RepoDigests: [], RepoTags: [$t]}' |
    tee "$FAKE_DIR/obj/image/$IMG" >"$FAKE_DIR/obj/image/${tag//\//_}"
  query
  [[ "$(reason)" == 'this host has no environment image to read the checkout with' ]]
  refute_read
  trusted "$TID" "$NEWPIN" 2026-06-01
  trusted "sha256:$(printf '9%.0s' {1..64})" "$PIN" 2025-01-01
  query
  [[ "$(reply_field '[.result.checkout, .result.image, (.result | has("container"))]')" == "[\"present\",\"$PIN\",false]" ]]
  grep -qF -- "--entrypoint sh -- $TID -c " "$FAKE_DIR/calls.log"
}

# provenance <pin>...: requireProvenance on, with only these pins verified on this host under the default policy.
provenance() {
  local pin
  set_config --arg v "$BATS_TEST_TMPDIR/verified" '.requireProvenance = true | .verifiedDir = $v'
  rm -rf -- "$BATS_TEST_TMPDIR/verified"
  mkdir -p -- "$BATS_TEST_TMPDIR/verified"
  for pin in "$@"; do
    printf '%s' 'fnkc-stats/positron-remote|.github/workflows/positron.yml|refs/heads/main' \
      >"$BATS_TEST_TMPDIR/verified/${pin##*@sha256:}"
  done
}
# marked <mark>: the stopped project container, created from $PIN, with that fnkcsh.provenance label.
marked() {
  jq -cn --arg id "$CID" --arg img "$IMG" --arg n "/$B" --arg repo "$REPOSITORY" --arg pin "$PIN" --arg m "$1" '
    {Id: $id, Name: $n, Image: $img, State: {Running: false},
     Config: {Env: ["FNKC_IMAGE_DIGEST=" + $pin], Labels: {"fnkcsh.managed": "1", "fnkcsh.user": "alice",
       "fnkcsh.project": "proj", "fnkcsh.repository": $repo, "fnkcsh.provenance": $m}}}' >"$FAKE_DIR/obj/container/$B"
}

@test "checkout: with requireProvenance only a marked container's image or a verified trusted image reads it" {
  provenance
  container false
  volume
  helper_out "$REPOSITORY" "$REV" "{\"image\": \"$NEWPIN\"}"
  # no mark, no verified image: unknown, nothing mounts the volume
  query
  [[ "$(reply_field '[.result.checkout, .result.reason]')" == '["unknown","this host has no environment image to read the checkout with"]' ]]
  refute_read
  # a trusted image whose digest was never verified here is not used either
  trusted "$TID" "$NEWPIN"
  query
  [[ "$(reply_field .result.checkout)" == '"unknown"' ]]
  refute_read
  # once verified it reads the checkout, and its pin is discovered
  provenance "$NEWPIN"
  query
  [[ "$(reply_field '[.result.checkout, .result.image]')" == "[\"present\",\"$NEWPIN\"]" ]]
  grep -qF -- "--entrypoint sh -- $TID -c " "$FAKE_DIR/calls.log"
  # a mark of another policy is not current; the current one lets the container's own image read it
  : >"$FAKE_DIR/calls.log"
  provenance
  marked "$PIN|other/repo|.github/workflows/positron.yml"
  query
  [[ "$(reply_field .result.checkout)" == '"unknown"' ]]
  refute_read
  marked "$PIN|fnkc-stats/positron-remote|.github/workflows/positron.yml"
  query
  [[ "$(reply_field '[.result.checkout, .result.image]')" == "[\"present\",\"$NEWPIN\"]" ]]
  grep -qF -- "--entrypoint sh -- $IMG -c " "$FAKE_DIR/calls.log"
}

# --- refusals and failures: unknown with the reason -----------------------------------------------------------

@test "checkout: a restored-archive volume or one that is not the user's is never mounted" {
  container false
  volume '{"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "proj", "fnkcsh.restore": "x"}'
  query
  [[ "$(reason)" == "refusing volume $B-project: it holds a restored archive (label fnkcsh.restore), not the project's own data; ask an administrator to inspect and remove it (docs/operations.md, restore)" ]]
  volume '{"fnkcsh.managed": "1", "fnkcsh.user": "bob", "fnkcsh.project": "proj"}'
  query
  [[ "$(reason)" == "refusing volume not owned by this user/project: $B-project" ]]
  volume '{}'
  query
  [[ "$(reason)" == "refusing volume not owned by this user/project: $B-project" ]]
  refute_read
}

@test "checkout: a container under the project's name that is not the user's is an error" {
  container false "$B" '{"fnkcsh.managed": "1", "fnkcsh.user": "bob", "fnkcsh.project": "proj"}'
  run --separate-stderr gateway 'agent checkout proj'
  assert_status 1
  [[ "$(reply_field .error)" == "\"refusing container not owned by this user/project: $B\"" ]]
  refute_read
}

@test "checkout: docker and helper failures surface as unknown with their reason" {
  container false
  volume
  helper_fails 125 'Error response from daemon: storage unavailable'
  query
  [[ "$(reason)" == 'cannot read existing checkout: docker failed with exit code 125 (details in the server journal)' ]]
  [[ "$output$stderr" != *'storage unavailable'* ]]
  journal_lines | tail -1 | grep -qF 'docker: Error response from daemon: storage unavailable'
  helper_fails 124 ''
  query
  [[ "$(reason)" == 'cannot read existing checkout: timed out after 20 s' ]]
  rm -f -- "$FAKE_DIR/helper.status"
  : >"$FAKE_DIR/fail.volume"
  query
  [[ "$(reason)" == 'cannot inspect project volume: docker failed with exit code 1 (details in the server journal)' ]]
}

@test "checkout: hostile helper output is refused value by value" {
  container false
  volume
  local good="{\"image\": \"$PIN\"}" case
  local -a cases=(
    "ssh://h/x;id/proj|$REV|$good|repository must be an SSH or HTTPS URL without embedded credentials or shell syntax"
    "ext::sh -c id|$REV|$good|repository must be an SSH or HTTPS URL without embedded credentials or shell syntax"
    "$REPOSITORY|HEAD|$good|not a Positron commit: 'HEAD'"
    "$REPOSITORY|$REV|{\"image\": \"ghcr.io/evil/r-env@sha256:$(printf 'd%.0s' {1..64})\"}|image not allowed on this host: ghcr.io/evil/r-env@sha256:$(printf 'd%.0s' {1..64}) (allowed: ghcr.io/fnkc-stats/r-env)"
    "$REPOSITORY|$REV|{\"image\": \"ghcr.io/fnkc-stats/r-env:latest\"}|image must be pinned as repository@sha256:<64 lowercase hex digits>: ghcr.io/fnkc-stats/r-env:latest"
    "$REPOSITORY|$REV|{\"image\": \"$PIN\\n\"}|container.json must contain an image digest"
    "$REPOSITORY|$REV|{\"image\": 1}|container.json must contain an image digest"
    "$REPOSITORY|$REV|{\"image\": \"$PIN\"} {}|container.json is not valid JSON"
    "$REPOSITORY|$REV|not json|container.json is not valid JSON"
  )
  for case in "${cases[@]}"; do
    IFS='|' read -r o h m want <<<"$case"
    helper_out "$o" "$h" "$m"
    query
    [[ "$(reason)" == "$want" ]] || {
      echo "case $case gave: $output" >&2
      return 1
    }
  done
  # Long hostile lines just under the limit are refused quickly (no quadratic string handling).
  local t0=$SECONDS
  {
    head -c 130000 /dev/zero | tr '\0' ' '
    printf 'x\n%s\n' "$REV"
  } >"$FAKE_DIR/helper.out"
  query
  [[ "$(reason)" == 'repository must be an SSH or HTTPS URL without embedded credentials or shell syntax' ]]
  {
    printf '%s\n' "$REPOSITORY"
    head -c 130000 /dev/zero | tr '\0' 'a'
    printf '\n'
  } >"$FAKE_DIR/helper.out"
  query
  [[ "$(reason)" == "not a Positron commit: 'aaaa"* && ${#output} -lt 1000 ]]
  ((SECONDS - t0 < 10))
  # Too much output is not read at all.
  head -c 200000 /dev/zero | tr '\0' 'x' >"$FAKE_DIR/helper.out"
  query
  [[ "$(reason)" == 'cannot read existing checkout: its output is too large' ]]
}

@test "checkout: a busy project lock is unknown after 5 s, not a wait for the start" {
  container false
  volume
  helper_out "$REPOSITORY" "$REV" "{\"image\": \"$PIN\"}"
  mkdir -p -- "$LOCKS"
  : >"$LOCKS/project-alice-proj.kernel"
  flock "$LOCKS/project-alice-proj.kernel" sleep 30 &
  local holder=$! t0=$SECONDS
  sleep 0.3
  query
  kill "$holder" 2>/dev/null || true
  [[ "$(reply_field .result.checkout)" == '"unknown"' ]]
  [[ "$(reason)" == "operation is busy; timed out waiting for $LOCKS/project-alice-proj.kernel" ]]
  ((SECONDS - t0 >= 4 && SECONDS - t0 < 20))
  refute_read
}

# hold_project <seconds> <command...>: hold the project lock in the background, as a start or removal does, and
# run the command just before giving it back; returns once the lock is held.
hold_project() {
  local lock="$LOCKS/project-alice-proj.kernel"
  mkdir -p -- "$LOCKS"
  : >"$lock"
  rm -f -- "$FAKE_DIR/held"
  flock "$lock" bash -c ': >"$1/held"; sleep "$2"; shift 2; "$@"' _ "$FAKE_DIR" "$@" &
  HOLDER=$!
  while [[ ! -e "$FAKE_DIR/held" ]]; do sleep 0.05; done
}

@test "checkout: a start that changes the container while it holds the lock: reply and read use the new one" {
  # The start will replace it with the user's running container of $REPOSITORY from $IMG, then let go.
  container true
  mv -- "$FAKE_DIR/obj/container/$B" "$BATS_TEST_TMPDIR/next"
  # Before: a stopped container of another repository with another image.
  container false
  jq -c --arg t "$TID" '.Image = $t | .Config.Labels["fnkcsh.repository"] = "ssh://git@git.example.org/team/other.git"' \
    "$FAKE_DIR/obj/container/$B" >"$BATS_TEST_TMPDIR/stale" && mv -- "$BATS_TEST_TMPDIR/stale" "$FAKE_DIR/obj/container/$B"
  volume
  helper_out "$REPOSITORY" "$REV" "{\"image\": \"$PIN\"}"
  hold_project 1.5 mv -- "$BATS_TEST_TMPDIR/next" "$FAKE_DIR/obj/container/$B"
  query
  wait "$HOLDER"
  [[ "$(result)" == "$(jq -cn --arg r "$REPOSITORY" --arg v "$REV" --arg i "$PIN" \
    '{container: {repository: $r, running: true}, checkout: "present", repository: $r, revision: $v, image: $i}')" ]]
  grep -q "^docker run .* --entrypoint sh -- $IMG -c " "$FAKE_DIR/calls.log"
  refute grep -q -- "$TID" "$FAKE_DIR/calls.log"
}

@test "checkout: a removal while the lock is held: no container and no checkout, never the stale container" {
  container false
  volume
  helper_out "$REPOSITORY" "$REV" "{\"image\": \"$PIN\"}"
  hold_project 1.5 rm -f -- "$FAKE_DIR/obj/container/$B" "$FAKE_DIR/obj/volume/$B-project"
  query
  wait "$HOLDER"
  [[ "$(result)" == '{"checkout":"none"}' ]]
  refute_read
}

@test "checkout: a busy lock still reports the container, read after the wait" {
  container true
  volume
  hold_project 8 true
  query
  kill "$HOLDER" 2>/dev/null || true
  [[ "$(reply_field .result.container)" == "$(jq -cn --arg r "$REPOSITORY" '{repository: $r, running: true}')" ]]
  [[ "$(reply_field .result.checkout)" == '"unknown"' ]]
  refute_read
}

# --- CHECKOUT_SCRIPT on real folders --------------------------------------------------------------------------

real() {
  container false
  volume
  : >"$FAKE_DIR/real"
  R="$FAKE_DIR/root"
  mkdir -p -- "$R"
}

@test "checkout script: a git checkout, an empty volume, and a volume without .git" {
  command -v git >/dev/null || skip 'needs git'
  real
  query
  [[ "$(reply_field .result.checkout)" == '"none"' ]]
  git -C "$R" init -q
  git -C "$R" remote add origin "$REPOSITORY"
  printf '{"image": "%s"}\n' "$PIN" >"$R/container.json"
  git -C "$R" add container.json
  git -C "$R" -c user.name=t -c user.email=t@example.org commit -qm init
  query
  [[ "$(reply_field '[.result.checkout, .result.repository, .result.revision, .result.image]')" == "[\"present\",\"$REPOSITORY\",\"$(git -C "$R" rev-parse HEAD)\",\"$PIN\"]" ]]
  rm -rf -- "$R/.git"
  query
  [[ "$(reason)" == 'cannot read existing checkout: nonempty project volume has no .git directory' ]]
}

@test "checkout script: a Git failure is reported separately from Docker stderr" {
  command -v git >/dev/null || skip 'needs git'
  real
  git -C "$R" init -q
  git -C "$R" remote add origin "$REPOSITORY"
  # The fake runs the helper, with an independent Docker diagnostic on stderr.
  printf '%s\n' 'Error response from daemon: storage unavailable' >"$FAKE_DIR/helper.err"
  query
  [[ "$(reason)" == 'cannot read existing checkout: fatal: '* ]]
  [[ "$output$stderr" != *'storage unavailable'* ]]
  [[ "$(reason)$stderr" != *"$REPOSITORY"* ]]
  journal_lines | tail -1 | grep -qF 'docker: Error response from daemon: storage unavailable'
}

@test "checkout script: an initialization counts only when ready; its request and manifest are read" {
  real
  mkdir -p -- "$R/.fnkc-init/repo"
  query
  [[ "$(reply_field .result.checkout)" == '"none"' ]]
  printf '%s\n%s\n' "$REPOSITORY" "$REV" >"$R/.fnkc-init/request"
  printf '{"image": "%s"}\n' "$PIN" >"$R/.fnkc-init/repo/container.json"
  : >"$R/.fnkc-init/ready"
  query
  [[ "$(reply_field '[.result.checkout, .result.repository, .result.revision, .result.image]')" == "[\"present\",\"$REPOSITORY\",\"$REV\",\"$PIN\"]" ]]
  # Partly promoted: the promoted container.json wins.
  printf '{"image": "%s"}\n' "$NEWPIN" >"$R/container.json"
  query
  [[ "$(reply_field .result.image)" == "\"$NEWPIN\"" ]]
}

@test "checkout script: symlinks and oversized files are not read" {
  real
  mkdir -p -- "$R/.fnkc-init/repo"
  : >"$R/.fnkc-init/ready"
  printf '%s\n%s\n' "$REPOSITORY" "$REV" >"$R/.fnkc-init/request"
  printf 'secret\n' >"$BATS_TEST_TMPDIR/secret"
  ln -s -- "$BATS_TEST_TMPDIR/secret" "$R/container.json"
  query
  [[ "$(reason)" == "cannot read existing checkout: $R/container.json is not a regular file" ]]
  rm -f -- "$R/container.json"
  head -c 70000 /dev/zero >"$R/.fnkc-init/repo/container.json"
  query
  [[ "$(reason)" == "cannot read existing checkout: $R/.fnkc-init/repo/container.json is too large (over 64 KiB)" ]]
  [[ "$output" != *secret* ]]
}
