#!/usr/bin/env bats
# shellcheck disable=SC2154 # stderr is set by bats run --separate-stderr
# server/lib/images.sh, server/requests/images.sh, server/admin/{resolve-image,record-image}.sh with the fake docker:
# digest pins, verified image IDs on the classic and containerd image stores, the moved-tag refusal, records, the
# images request, and docker failures that must surface.

bats_require_minimum_version 1.5.0

setup() {
  load '../helpers/common'
  load '../helpers/gateway'
  setup_gateway getent
  export FNKC_LOG=stderr
  STAGING="$BATS_TEST_TMPDIR/staging"
  set_config --arg d "$BATS_TEST_TMPDIR/locks" --arg s "$STAGING" \
    '.lockDir = $d | .imageStagingDir = $s | .requireProvenance = false'
  fake_reply -o "fnkcsh:x:$(id -u):$(id -g)::$BATS_TEST_TMPDIR/home:/usr/sbin/nologin" -- getent passwd -- fnkcsh
  REPO=ghcr.io/fnkc-stats/r-env
  HEX="$(printf 'd%.0s' {1..64})"
  IMAGE="$REPO@sha256:$HEX"
  PIN="$IMAGE"
  TAG="fnkcsh.local/$REPO:sha256-$HEX"
  SHARED="$REPO:sha256-$HEX" # positron-remote's upload tag
  ID_A="sha256:$(printf 'a%.0s' {1..64})"
  ID_B="sha256:$(printf 'b%.0s' {1..64})"
  RECORD="$STAGING/loaded/$HEX"
  # docker image|container inspect -- <refs...>: each from $FAKE_DIR/objects/<ref with "/" as "_">, as Docker
  # does: the objects found are printed, a missing one fails the call with "No such ...".
  mkdir -p -- "$FAKE_DIR/objects"
  local kind d
  for kind in image container; do
    d="$(fake_dir docker "$kind" inspect)"
    cat >"$d/run" <<'EOF'
#!/usr/bin/env bash
shift 3
found=() rc=0
for ref in "$@"; do
  f="$FAKE_DIR/objects/${ref//\//_}"
  if [[ -f "$f" ]]; then found+=("$f"); else echo "Error: No such object: $ref" >&2; rc=1; fi
done
if ((${#found[@]})); then jq -cs . "${found[@]}"; else echo '[]'; fi
exit "$rc"
EOF
    chmod +x -- "$d/run"
  done
}

set_config() {
  jq "$@" "$GW_CONFIG" >"$GW_CONFIG.new" && mv -- "$GW_CONFIG.new" "$GW_CONFIG"
}

# put <ref> <json>: what docker inspect shows for <ref>.
put() { printf '%s\n' "$2" >"$FAKE_DIR/objects/${1//\//_}"; }

# img <id> [repoDigests] [repoTags] [created] [labels]: an image as docker image inspect shows it.
img() {
  jq -cn --arg id "$1" --argjson d "${2:-[]}" --argjson t "${3:-[]}" --arg c "${4-}" --argjson l "${5:-{\}}" \
    '{Id: $id, RepoDigests: $d, RepoTags: $t, Architecture: "amd64", Size: 100, Config: {Labels: $l}}
     + (if $c == "" then {} else {Created: $c} end)'
}

pulled() { put "$PIN" "$(img "$1" "[\"$PIN\"]")"; }
uploaded() { put "$TAG" "$(img "$1" '[]' "[\"$TAG\"]")"; }
record() { mkdir -p -- "$STAGING/loaded" && printf '%s\n' "$1" >"$RECORD"; }

# ctr <id64> <name> <user> <project> <image id> <created from> [pin] [running]: a managed container.
ctr() {
  local c
  c="$(jq -cn --arg n "/$2" --arg u "$3" --arg p "$4" --arg i "$5" --arg f "$6" --arg pin "${7-$PIN}" \
    --argjson r "${8:-true}" '{Id: "x", Name: $n, Image: $i, State: {Running: $r},
      Config: {Image: $f, Env: ["PATH=/usr/bin", "FNKC_IMAGE_DIGEST=\($pin)"],
        Labels: {"fnkcsh.managed": "1", "fnkcsh.user": $u, "fnkcsh.project": $p}}}')"
  put "$1" "$c"
}

# containers <id64...>: the managed-container listing.
containers() {
  local IFS=$'\n'
  fake_reply -o "$*" -- docker ps -aq --no-trunc --filter label=fnkcsh.managed=1
}

C1="$(printf '1%.0s' {1..64})" C2="$(printf '2%.0s' {1..64})" C3="$(printf '3%.0s' {1..64})"
C4="$(printf '4%.0s' {1..64})" C5="$(printf '5%.0s' {1..64})"

# call <function> [arg...]: an images.sh function in a fresh strict-mode bash after config_require.
call() {
  bash -c 'source "$FNKC_LIB/config.sh"; config_require "$GW_CONFIG"; source "$FNKC_LIB/images.sh"; "$@"' call "$@"
}

# on_host <image>: the variables image_on_host sets.
on_host() {
  bash -c 'source "$FNKC_LIB/config.sh"; config_require "$GW_CONFIG"; source "$FNKC_LIB/images.sh"
    image_on_host "$1"; echo "$IMAGE_STATE ${IMAGE_ID:--} ${IMAGE_STRAY_ID:--} ${IMAGE_RECORDED:--}"' on_host "$@"
}

admin() {
  local sub="$1"
  shift
  bash "$REPO_ROOT/server/admin/$sub.sh" --agent-config "$GW_CONFIG" "$@"
}

refute_docker_verb() {
  refute grep -qE "^docker ($1)( |\$)" "$FAKE_DIR/calls.log"
}

# --- pins and checks --------------------------------------------------------------------------------------------

@test "images_check: pinned images of allowed repositories only; a tag next to the digest is ignored" {
  run call images_check "$IMAGE"
  assert_status 0
  run call images_check "$REPO:4.5@sha256:$HEX"
  assert_status 0
  run call images_uploaded_tag "$REPO:4.5@sha256:$HEX"
  [ "$output" = "$TAG" ]
  # Our own name space: a registry port's ":" becomes "_", a Docker Hub repository gets its docker.io registry.
  run call images_uploaded_tag "localhost:5000/r-env:x@sha256:$HEX"
  [ "$output" = "fnkcsh.local/localhost_5000/r-env:sha256-$HEX" ]
  run call images_uploaded_tag "registry.example:5000/team/env@sha256:$HEX"
  [ "$output" = "fnkcsh.local/registry.example_5000/team/env:sha256-$HEX" ]
  run call images_uploaded_tag "team/env@sha256:$HEX"
  [ "$output" = "fnkcsh.local/docker.io/team/env:sha256-$HEX" ]
  run call images_uploaded_tag "localhost/env@sha256:$HEX"
  [ "$output" = "fnkcsh.local/localhost/env:sha256-$HEX" ]
  # Docker reads a lone first component as a Docker Hub repository, even with a ".".
  run call images_uploaded_tag "my.env@sha256:$HEX"
  [ "$output" = "fnkcsh.local/docker.io/my.env:sha256-$HEX" ]
  run call images_pin "localhost:5000/r-env:x@sha256:$HEX"
  [ "$output" = "localhost:5000/r-env@sha256:$HEX" ]
  run call images_check "$REPO:latest"
  assert_status 1
  assert_output_contains 'image must be pinned as repository@sha256:'
  run call images_check "ghcr.io/evil/r-env@sha256:$HEX"
  assert_status 1
  assert_output_contains "image not allowed on this host: ghcr.io/evil/r-env@sha256:$HEX (allowed: $REPO)"
  run call images_check "$REPO-x@sha256:$HEX"
  assert_status 1
  local bad
  for bad in "-$IMAGE" "$IMAGE x" "$IMAGE"$'\n' "$REPO@sha256:${HEX^^}" "$REPO\$(id)@sha256:$HEX" ''; do
    run call images_check "$bad"
    assert_status 1
  done
  refute_called docker
}

# --- image_on_host: both stores, records, moved tags -------------------------------------------------------------

@test "image_on_host: a pulled image is used by Docker's image for repository@digest" {
  pulled "$ID_A"
  run on_host "$IMAGE"
  assert_status 0
  [ "$output" = "ready $ID_A - -" ]
}

@test "image_on_host: a pulled image that does not carry the digest is refused" {
  put "$PIN" "$(img "$ID_A" "[\"$REPO@sha256:$(printf 'e%.0s' {1..64})\"]")"
  run on_host "$IMAGE"
  assert_status 1
  assert_output_contains "Docker's image for $PIN does not carry that digest; refusing it"
}

@test "image_on_host: containerd store, pull and upload with different IDs: the pulled one, the tag is stray" {
  pulled "$ID_A"
  uploaded "$ID_B"
  run on_host "$IMAGE"
  [ "$output" = "ready $ID_A $ID_B -" ]
  # classic store: one image under both names, nothing stray
  uploaded "$ID_A"
  run on_host "$IMAGE"
  [ "$output" = "ready $ID_A - -" ]
}

@test "image_on_host: an upload is ready only while its tag names the recorded ID" {
  uploaded "$ID_A"
  run on_host "$IMAGE"
  [ "$output" = "unrecorded $ID_A - -" ]
  record "$ID_A"
  run on_host "$IMAGE"
  [ "$output" = "ready $ID_A - -" ]
  record "$ID_B"
  run on_host "$IMAGE"
  [ "$output" = "moved $ID_A - $ID_B" ]
  record 'sha256:short'
  run on_host "$IMAGE"
  [ "$output" = "invalid $ID_A - -" ]
  rm -f -- "$RECORD" && mkdir -p -- "$RECORD"
  run on_host "$IMAGE"
  [ "$output" = "invalid $ID_A - -" ]
  rmdir -- "$RECORD" && mkfifo -- "$RECORD"
  run timeout 10 bash -c "$(declare -f on_host); on_host \"\$1\"" _ "$IMAGE"
  [ "$output" = "invalid $ID_A - -" ]
}

@test "image_on_host: absent, and an unexpected image ID is refused" {
  run on_host "$IMAGE"
  [ "$output" = "absent - - -" ]
  uploaded 'sha256:../../x'
  run on_host "$IMAGE"
  assert_status 1
  assert_output_contains "unexpected image ID for $TAG"
}

@test "image_on_host: a failing docker inspect surfaces, it is never taken for absent" {
  rm -rf -- "$FAKE_DIR/docker/image/inspect"
  fake_reply -e 'Cannot connect to the Docker daemon' -s 1 -- docker image inspect
  run on_host "$IMAGE"
  assert_status 1
  assert_output_contains 'cannot inspect image: Cannot connect to the Docker daemon'
  rm -rf -- "$FAKE_DIR/docker/image/inspect"
  fake_reply -o 'not json' -- docker image inspect
  run on_host "$IMAGE"
  assert_status 1
  assert_output_contains 'unexpected output from docker'
}

# --- resolve-image ----------------------------------------------------------------------------------------------

@test "resolve-image prints the verified ID of a pulled or recorded image" {
  pulled "$ID_A"
  run --separate-stderr admin resolve-image "$IMAGE"
  assert_status 0
  [ "$output" = "$ID_A" ]
  rm -f -- "$FAKE_DIR/objects/${PIN//\//_}"
  uploaded "$ID_B"
  record "$ID_B"
  run --separate-stderr admin resolve-image "$IMAGE"
  assert_status 0
  [ "$output" = "$ID_B" ]
}

@test "resolve-image works outside the gateway account with no lock directory" {
  fake_reply -o "othergw:x:$(($(id -u) + 1)):$(id -g)::$BATS_TEST_TMPDIR/home:/usr/sbin/nologin" -- getent passwd -- othergw
  pulled "$ID_A"

  run --separate-stderr admin resolve-image --account othergw -- "$IMAGE"
  assert_status 0
  [ "$output" = "$ID_A" ]
  [ ! -e "$BATS_TEST_TMPDIR/locks" ]
}

@test "resolve-image refuses a moved tag, an unrecorded or damaged upload and a missing image" {
  uploaded "$ID_A"
  record "$ID_B"
  run admin resolve-image "$IMAGE"
  assert_status 1
  assert_output_contains "$TAG now names $ID_A, not the image $ID_B that was uploaded for $IMAGE; refusing it"
  rm -f -- "$RECORD"
  run admin resolve-image "$IMAGE"
  assert_status 1
  assert_output_contains "no record of the upload of $IMAGE on this host"
  assert_output_contains "sudo /opt/fnkc-ctl-sh/fnkc-ctl admin record-image $IMAGE"
  record garbage
  run admin resolve-image "$IMAGE"
  assert_status 1
  assert_output_contains "names no image ID: its tag $TAG cannot be trusted"
  rm -f -- "$FAKE_DIR/objects/${TAG//\//_}"
  run admin resolve-image "$IMAGE"
  assert_status 1
  assert_output_contains "image not on this host: $IMAGE"
}

@test "resolve-image tells a non-root caller to use sudo when the upload record is inaccessible" {
  uploaded "$ID_A"
  record "$ID_A"
  chmod 600 -- "$STAGING"
  run --separate-stderr admin resolve-image "$IMAGE"
  chmod 700 -- "$STAGING"
  assert_status 1
  [[ "$stderr" == *"reading the upload record requires root"* ]]
  [[ "$stderr" == *"sudo /opt/fnkc-ctl-sh/fnkc-ctl admin resolve-image"* ]]
  [[ "$stderr" != *"no record of the upload"* ]]

  chmod 000 -- "$RECORD"
  run --separate-stderr admin resolve-image "$IMAGE"
  chmod 600 -- "$RECORD"
  assert_status 1
  [[ "$stderr" == *"reading the upload record requires root"* ]]

  pulled "$ID_A"
  chmod 600 -- "$STAGING"
  run --separate-stderr admin resolve-image "$IMAGE"
  chmod 700 -- "$STAGING"
  assert_status 0
  [ "$output" = "$ID_A" ]
}

@test "resolve-image: unpinned, not allowed or unverified images are refused before any docker call" {
  run admin resolve-image "$REPO:latest"
  assert_status 1
  run admin resolve-image "ghcr.io/evil/r-env@sha256:$HEX"
  assert_status 1
  assert_output_contains 'image not allowed on this host'
  set_config '.requireProvenance = true'
  pulled "$ID_A"
  run admin resolve-image "$IMAGE"
  assert_status 1
  assert_output_contains 'has not passed provenance verification on this host'
  run admin resolve-image
  assert_status 1
  assert_output_contains 'usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin resolve-image'
  run admin resolve-image "$IMAGE" "$IMAGE"
  assert_output_contains 'usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin resolve-image'
  run admin resolve-image --bogus "$IMAGE"
  assert_output_contains 'usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin resolve-image'
  refute_called docker
}

# --- record-image -----------------------------------------------------------------------------------------------

@test "record-image records an unrecorded upload a project container proves, as the account, and journals it" {
  uploaded "$ID_A"
  ctr "$C1" fnkcsh-alice-proj alice proj "$ID_A" "$TAG"
  ctr "$C2" fnkcsh-bob-other bob other "$ID_A" "$ID_A" "$REPO:x@sha256:$HEX" false
  containers "$C1" "$C2"
  SUDO_USER=admin1 run --separate-stderr admin record-image "$IMAGE"
  assert_status 0
  [ "$(cat "$RECORD")" = "$ID_A" ]
  [ "$(stat -c %a "$RECORD")" = 600 ]
  [ "$(stat -c %a "$STAGING/loaded")" = 700 ]
  [[ "$stderr" == *"recorded $IMAGE as $ID_A (the image of fnkcsh-alice-proj, fnkcsh-bob-other)"* ]]
  run journal_lines
  assert_output_contains 'command=admin-record-image by=admin1'
  assert_output_contains "recorded=true id=$ID_A"
  assert_output_contains 'result=ok'
  # now ready: nothing more to record
  SUDO_USER=admin1 run --separate-stderr admin record-image "$IMAGE"
  assert_status 0
  [[ "$stderr" == *'needs no record'* ]]
}

@test "record-image refuses without proof and never overwrites a damaged record or a moved tag" {
  uploaded "$ID_A"
  containers
  run --separate-stderr admin record-image "$IMAGE"
  assert_status 1
  [[ "$stderr" == *"no project container on this host pins $PIN"* ]]
  [ ! -e "$RECORD" ]
  run journal_lines
  assert_output_contains 'result=error'
  assert_output_contains 'no project container on this host pins'

  # one pinned container runs another image: the tag moved since
  ctr "$C1" fnkcsh-alice-proj alice proj "$ID_A" "$TAG"
  ctr "$C2" fnkcsh-alice-two alice two "$ID_B" "$TAG"
  containers "$C1" "$C2"
  run --separate-stderr admin record-image "$IMAGE"
  assert_status 1
  [[ "$stderr" == *"fnkcsh-alice-two runs $ID_B, not $ID_A that $TAG names"* ]]
  [ ! -e "$RECORD" ]

  # pinned, but created from something else; containers that are not project containers prove nothing
  ctr "$C1" fnkcsh-alice-proj alice proj "$ID_A" "$REPO:latest"
  ctr "$C2" fnkcsh.recovery.alice.proj alice proj "$ID_A" "$TAG"
  ctr "$C3" fnkcsh-bob-proj alice proj "$ID_A" "$TAG"
  # labels outside names.sh's user and project patterns, even with the matching name
  ctr "$C4" fnkcsh-alice-.x alice .x "$ID_A" "$TAG"
  ctr "$C5" fnkcsh-Alice-proj Alice proj "$ID_A" "$TAG"
  containers "$C1" "$C2" "$C3" "$C4" "$C5"
  run --separate-stderr admin record-image "$IMAGE"
  assert_status 1
  [[ "$stderr" == *"fnkcsh-alice-proj was not created from $TAG or $ID_A; nothing recorded"* ]]
  [ ! -e "$RECORD" ]

  record "$ID_B"
  run --separate-stderr admin record-image "$IMAGE"
  assert_status 1
  [[ "$stderr" == *"$TAG now names $ID_A, not the image $ID_B that was uploaded for $IMAGE; nothing recorded"* ]]
  [ "$(cat "$RECORD")" = "$ID_B" ]
  record garbage
  run --separate-stderr admin record-image "$IMAGE"
  assert_status 1
  [[ "$stderr" == *'names no image ID; it is not overwritten'* ]]
  [ "$(cat "$RECORD")" = garbage ]
  rm -f -- "$FAKE_DIR/objects/${TAG//\//_}"
  run --separate-stderr admin record-image "$IMAGE"
  assert_status 1
  [[ "$stderr" == *'is not on this host: there is nothing to record'* ]]
}

@test "record-image: a failing docker listing surfaces with a journal line, nothing recorded" {
  uploaded "$ID_A"
  fake_reply -e 'Cannot connect to the Docker daemon' -s 1 -- docker ps
  run --separate-stderr admin record-image "$IMAGE"
  assert_status 1
  [[ "$stderr" == *'Cannot connect to the Docker daemon'* ]]
  [ ! -e "$RECORD" ]
  run journal_lines
  assert_output_contains 'command=admin-record-image'
  assert_output_contains 'result=error'
}

@test "record-image: hostile or unpinned images are refused before docker and before the journal" {
  local bad
  for bad in "$REPO:latest" "-$IMAGE" "ghcr.io/evil/r-env@sha256:$HEX" "$IMAGE"$'\n'; do
    run --separate-stderr admin record-image -- "$bad"
    assert_status 1
  done
  refute_called docker
  [ ! -e "$BATS_TEST_TMPDIR/locks" ]
  [ ! -s "$FAKE_DIR/journal" ]
}

@test "record-image: a caller that is neither root nor the account is refused" {
  fake_reply -o "fnkcsh:x:$(($(id -u) + 1)):$(id -g)::$BATS_TEST_TMPDIR/home:/usr/sbin/nologin" -- getent passwd -- fnkcsh
  mkdir -p -- "$BATS_TEST_TMPDIR/locks"
  run --separate-stderr admin record-image "$IMAGE"
  assert_status 1
  [[ "$stderr" == *'admin commands require root'* ]]
  refute_called docker
}

# --- the images request -----------------------------------------------------------------------------------------

@test "images: allowed images with their pins, counts, own projects only, newest first" {
  set_config --arg r "$REPO" '.allowedImages = [$r, "registry.example/team/env"]'
  local other h2
  other="sha256:$(printf 'c%.0s' {1..64})"
  h2="$(printf 'f%.0s' {1..64})"
  fake_reply -o "$ID_A"$'\n'"$ID_B"$'\n'"$other"$'\n'"$ID_A" -- docker image ls -q --no-trunc
  put "$ID_A" "$(img "$ID_A" "[\"$PIN\", \"ghcr.io/evil/r-env@sha256:$HEX\"]" \
    "[\"fnkcsh.local/$REPO:sha256-$h2\", \"$REPO:latest\", \"fnkcsh.local/ghcr.io/evil/r-env:sha256-$h2\"]" \
    2026-01-01T00:00:00Z '{"r-env.r": "4.5.1", "positron.version": "2026.07.1-5", "secret": "x"}')"
  # positron-remote's shared upload tags (<repository>:sha256-<hex>) are no pins: never listed.
  put "$ID_B" "$(img "$ID_B" '[]' \
    "[\"fnkcsh.local/registry.example/team/env:sha256-$HEX\", \"registry.example/team/env:sha256-$h2\"]" \
    2026-03-01T00:00:00Z)"
  put "$other" "$(img "$other" "[\"docker.io/library/ubuntu@sha256:$HEX\"]" "[\"$SHARED\"]")"
  ctr "$C1" fnkcsh-alice-proj alice proj "$ID_A" "$TAG"
  ctr "$C2" fnkcsh-bob-secret bob secret "$ID_A" "$TAG" "$PIN" false
  ctr "$C3" fnkcsh.recovery.alice.old alice old "$ID_A" "$TAG"
  # a project label outside names.sh's pattern is no project, even with the matching name
  ctr "$C4" fnkcsh-alice-.x alice .x "$ID_A" "$TAG"
  containers "$C1" "$C2" "$C3" "$C4"
  run --separate-stderr gateway 'agent images'
  assert_status 0
  [ "$(reply_field '.result | map(.id)')" = "[\"$ID_B\",\"$ID_A\"]" ]
  [ "$(reply_field '.result[0].references')" = "[\"registry.example/team/env@sha256:$HEX\"]" ]
  [ "$(reply_field '.result[1].references')" = "[\"$PIN\",\"$REPO@sha256:$h2\"]" ]
  [ "$(reply_field '.result[1].labels')" = '{"r-env.r":"4.5.1","positron.version":"2026.07.1-5"}' ]
  [ "$(reply_field '.result[1] | [.containers, .running, .projects, .size, .architecture, .created]')" = \
    '[4,3,["proj"],100,"amd64","2026-01-01T00:00:00Z"]' ]
  [ "$(reply_field '.result[0] | [.containers, .running, .projects]')" = '[0,0,[]]' ]
  [[ "$output" != *secret* ]]
}

@test "images: no images is an empty list; a failing docker is an error reply" {
  fake_reply -o '' -- docker image ls -q --no-trunc
  containers
  run --separate-stderr gateway 'agent images'
  assert_status 0
  [ "$(reply_field .result)" = '[]' ]
  rm -rf -- "$FAKE_DIR/docker/image/ls"
  fake_reply -e 'Cannot connect to the Docker daemon' -s 1 -- docker image ls
  run --separate-stderr gateway 'agent images'
  assert_status 1
  [ "$(reply_field .ok)" = false ]
  rm -rf -- "$FAKE_DIR/docker/image/ls"
  fake_reply -o 'sha256:$(id)' -- docker image ls -q --no-trunc
  run --separate-stderr gateway 'agent images'
  assert_status 1
  [ "$(reply_field .ok)" = false ]
}

@test "images: arguments are refused" {
  run --separate-stderr gateway 'agent images x'
  assert_status 1
  [ "$(reply_field .error)" = '"too many arguments"' ]
  refute_called docker
}
