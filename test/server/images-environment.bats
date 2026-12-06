#!/usr/bin/env bats
# shellcheck disable=SC2154 # stderr is set by bats run --separate-stderr
# server/lib/images.sh images_environment (agent.ts environment, imageId, untagStray) with the fake docker: the start's
# image ID, the running container's unrecorded upload accepted untrusted, pullImages under the image-store lock, stray
# upload tags, and docker failures that must surface.

bats_require_minimum_version 1.5.0

setup() {
  load '../helpers/common'
  load '../helpers/gateway'
  setup_gateway
  export FNKC_LOG=stderr
  STAGING="$BATS_TEST_TMPDIR/staging"
  LOCKS="$BATS_TEST_TMPDIR/locks"
  export LOCKS
  set_config --arg d "$LOCKS" --arg s "$STAGING" '.lockDir = $d | .imageStagingDir = $s | .requireProvenance = false'
  REPO=ghcr.io/fnkc-stats/r-env
  HEX="$(printf 'd%.0s' {1..64})"
  IMAGE="$REPO@sha256:$HEX"
  PIN="$IMAGE"
  TAG="fnkcsh.local/$REPO:sha256-$HEX"
  SHARED="$REPO:sha256-$HEX" # positron-remote's upload tag
  ID_A="sha256:$(printf 'a%.0s' {1..64})"
  ID_B="sha256:$(printf 'b%.0s' {1..64})"
  RECORD="$STAGING/loaded/$HEX"
  export PIN
  # docker image inspect -- <ref>: from $FAKE_DIR/objects/<ref with "/" as "_">; a missing one fails with "No such".
  mkdir -p -- "$FAKE_DIR/objects"
  INSPECT="$(fake_dir docker image inspect)"
  cat >"$INSPECT/run" <<'EOF'
#!/usr/bin/env bash
f="$FAKE_DIR/objects/${4//\//_}"
if [[ -f "$f" ]]; then jq -cs . "$f"; else echo "Error: No such object: $4" >&2; echo '[]'; exit 1; fi
EOF
  chmod +x -- "$INSPECT/run"
}

set_config() {
  jq "$@" "$GW_CONFIG" >"$GW_CONFIG.new" && mv -- "$GW_CONFIG.new" "$GW_CONFIG"
}

put() { printf '%s\n' "$2" >"$FAKE_DIR/objects/${1//\//_}"; }
img() { jq -cn --arg id "$1" --argjson d "${2:-[]}" --argjson t "${3:-[]}" '{Id: $id, RepoDigests: $d, RepoTags: $t}'; }
pulled() { put "$PIN" "$(img "$1" "[\"$PIN\"]")"; }
uploaded() { put "$TAG" "$(img "$1" '[]' "[\"$TAG\"]")"; }
record() { mkdir -p -- "$STAGING/loaded" && printf '%s\n' "$1" >"$RECORD"; }
pull_images() { set_config '.pullImages = true'; }

# env <image> [running-id]: images_environment in a fresh strict-mode bash; prints ENV_ID (or -), ENV_TRUSTED and
# IMAGE_STATE.
env_of() {
  bash -c 'source "$FNKC_LIB/config.sh"; config_require "$GW_CONFIG"; source "$FNKC_LIB/images.sh"
    images_environment "$@"; echo "${ENV_ID:--} $ENV_TRUSTED $IMAGE_STATE"' env_of "$@"
}

# --- without pullImages -----------------------------------------------------------------------------------------

@test "images_environment: a pulled or a recorded upload is trusted; nothing is pulled or locked" {
  pulled "$ID_A"
  run --separate-stderr env_of "$IMAGE"
  assert_status 0
  [ "$output" = "$ID_A true ready" ]
  [ -z "$stderr" ]
  rm -- "$FAKE_DIR/objects/${PIN//\//_}"
  uploaded "$ID_B"
  record "$ID_B"
  run --separate-stderr env_of "$IMAGE" "$ID_A"
  assert_status 0
  [ "$output" = "$ID_B true ready" ]
  refute grep -q '^docker pull' "$FAKE_DIR/calls.log"
  [ ! -e "$LOCKS/image-store.kernel" ]
}

@test "images_environment: an absent image is missing (status 0, no warning) and is not pulled by default" {
  run --separate-stderr env_of "$IMAGE"
  assert_status 0
  [ "$output" = "- false absent" ]
  [ -z "$stderr" ]
  refute grep -q '^docker pull' "$FAKE_DIR/calls.log"
}

@test "images_environment: an unrecorded upload is accepted untrusted only as the running container's own image" {
  uploaded "$ID_A"
  run --separate-stderr env_of "$IMAGE" "$ID_A"
  assert_status 0
  [ "$output" = "$ID_A false unrecorded" ]
  [[ "$stderr" == *"warning]: $TAG on this host has no record of its upload; the running project keeps it"* ]]
  run --separate-stderr env_of "$IMAGE" "$ID_B"
  assert_status 0
  [ "$output" = "- false unrecorded" ]
  [[ "$stderr" == *"$TAG on this host has no record of its upload; it is not used, and the image will be sent"* ]]
  run --separate-stderr env_of "$IMAGE"
  [ "$output" = "- false unrecorded" ]
}

@test "images_environment: a moved tag or a damaged record is never used, not even for the running container" {
  uploaded "$ID_A"
  record "$ID_B"
  run --separate-stderr env_of "$IMAGE" "$ID_A"
  assert_status 0
  [ "$output" = "- false moved" ]
  [[ "$stderr" == *"$TAG on this host names another image than was uploaded; it is not used"* ]]
  printf 'garbage\n' >"$RECORD"
  run --separate-stderr env_of "$IMAGE" "$ID_A"
  assert_status 0
  [ "$output" = "- false invalid" ]
  [[ "$stderr" == *"$TAG on this host has a damaged record of its upload"* ]]
}

@test "images_environment: an invalid image or running ID dies before any docker call" {
  local bad
  for bad in "sha256:${HEX:0:10}" "-$ID_A" "$ID_A x" "${ID_A^^}" "$ID_A"$'\n'; do
    run env_of "$IMAGE" "$bad"
    assert_status 1
    assert_output_contains 'images_environment: invalid running image ID'
  done
  run env_of "$REPO:latest"
  assert_status 1
  refute_called docker
}

@test "images_environment: a failing docker inspect surfaces" {
  fake_reply -e 'permission denied while trying to connect to the Docker daemon socket' -s 1 -- docker image inspect
  rm -- "$INSPECT/run"
  run env_of "$IMAGE"
  assert_status 1
  assert_output_contains 'cannot inspect image: permission denied'
}

# --- stray upload tags ------------------------------------------------------------------------------------------

@test "images_environment: a stray upload tag next to the pulled image is removed with a warning" {
  pulled "$ID_A"
  uploaded "$ID_B"
  fake_reply -s 0 -- docker image rm
  run --separate-stderr env_of "$IMAGE"
  assert_status 0
  [ "$output" = "$ID_A true ready" ]
  assert_called docker image rm --no-prune -- "$TAG"
  [[ "$stderr" == *"warning]: $TAG names $ID_B, not the image Docker pulled for $IMAGE, which is used; the stray tag was removed"* ]]
}

@test "images_environment: positron-remote's shared upload tag is neither used nor removed" {
  put "$SHARED" "$(img "$ID_B" '[]' "[\"$SHARED\"]")"
  record "$ID_B"
  run --separate-stderr env_of "$IMAGE" "$ID_B"
  assert_status 0
  [ "$output" = "- false absent" ]
  [ -z "$stderr" ]
  pulled "$ID_A"
  run --separate-stderr env_of "$IMAGE"
  assert_status 0
  [ "$output" = "$ID_A true ready" ]
  [ -z "$stderr" ]
  refute grep -q '^docker image rm' "$FAKE_DIR/calls.log"
  refute grep -qF -- " $SHARED" "$FAKE_DIR/calls.log"
}

@test "images_environment: a stray tag a container still uses is only noted; other untag failures warn" {
  pulled "$ID_A"
  uploaded "$ID_B"
  fake_reply -e $'Error response from daemon: conflict\nimage is being used by running container 1111' -s 1 \
    -- docker image rm
  fake_reply -o "$(printf '1%.0s' {1..64})" -- docker ps
  run --separate-stderr env_of "$IMAGE"
  assert_status 0
  [ "$output" = "$ID_A true ready" ]
  assert_called docker ps -aq --no-trunc --filter "ancestor=$ID_B"
  [[ "$stderr" == *"info]: $TAG names $ID_B"*"the stray tag stays while a container uses that image"* ]]
  [[ "$stderr" != *warning* ]]
  fake_reply -o '' -- docker ps
  run --separate-stderr env_of "$IMAGE"
  assert_status 0
  [ "$output" = "$ID_A true ready" ]
  [[ "$stderr" == *"warning]: $TAG names $ID_B"*"could not remove the stray tag (image is being used by running container 1111)"* ]]
  fake_reply -e 'Cannot connect to the Docker daemon' -s 1 -- docker ps
  run --separate-stderr env_of "$IMAGE"
  assert_status 0
  [[ "$stderr" == *"warning]: "*"could not remove the stray tag"* ]]
}

# --- pullImages -------------------------------------------------------------------------------------------------

@test "pullImages: a missing image is pulled by digest under the image-store lock and then used" {
  pull_images
  # The pull checks that the lock is held by trying it, and then makes the image appear.
  cat >"$(fake_dir docker pull)/run" <<'EOF'
#!/usr/bin/env bash
f="$LOCKS/image-store.kernel"
if [[ -f "$f" ]] && ! flock -n "$f" true; then echo held >"$FAKE_DIR/lock"; else echo free >"$FAKE_DIR/lock"; fi
jq -cn --arg p "$PIN" '{Id: ("sha256:" + ("a" * 64)), RepoDigests: [$p], RepoTags: []}' >"$FAKE_DIR/objects/${PIN//\//_}"
EOF
  chmod +x -- "$FAKE_DIR/docker/pull/run"
  run --separate-stderr env_of "$REPO:4.5@sha256:$HEX"
  assert_status 0
  [ "$output" = "$ID_A true ready" ]
  assert_called docker pull -q -- "$PIN"
  [ "$(cat "$FAKE_DIR/lock")" = held ]
  [[ "$stderr" == *"info]: Pulling immutable environment $PIN"* ]]
  [[ "$stderr" != *warning* ]]
}

@test "pullImages: an image that appeared while waiting for the lock is not pulled again" {
  pull_images
  # Third inspect (the pin, under the lock): another start pulled it meanwhile.
  cat >"$INSPECT/run.3" <<'EOF'
#!/usr/bin/env bash
jq -cn --arg p "$PIN" '[{Id: ("sha256:" + ("a" * 64)), RepoDigests: [$p], RepoTags: []}]'
EOF
  chmod +x -- "$INSPECT/run.3"
  run --separate-stderr env_of "$IMAGE"
  assert_status 0
  [ "$output" = "$ID_A true ready" ]
  refute grep -q '^docker pull' "$FAKE_DIR/calls.log"
  [ -e "$LOCKS/image-store.kernel" ]
}

@test "pullImages: a failed pull is a warning with Docker's last line and leaves the image missing" {
  pull_images
  fake_reply -e $'Pulling...\nError response from daemon: Get "https://ghcr.io/v2/": dial tcp: i/o timeout' -s 1 \
    -- docker pull
  run --separate-stderr env_of "$IMAGE"
  assert_status 0
  [ "$output" = "- false absent" ]
  [[ "$stderr" == *"warning]: could not pull $PIN (Error response from daemon: Get \"https://ghcr.io/v2/\": dial tcp: i/o timeout); it will be sent from your computer"* ]]
  [[ "$stderr" != *Pulling...* ]]
}

@test "pullImages: a pull Docker does not show by its digest leaves the image missing" {
  pull_images
  fake_reply -s 0 -- docker pull
  run --separate-stderr env_of "$IMAGE"
  assert_status 0
  [ "$output" = "- false absent" ]
  [[ "$stderr" == *"could not pull $PIN (Docker does not show it by its digest)"* ]]
}

@test "pullImages: the running container's unrecorded upload is used without a pull; another tag is pulled over" {
  pull_images
  uploaded "$ID_B"
  run --separate-stderr env_of "$IMAGE" "$ID_B"
  assert_status 0
  [ "$output" = "$ID_B false unrecorded" ]
  refute grep -q '^docker pull' "$FAKE_DIR/calls.log"
  cat >"$(fake_dir docker pull)/run" <<'EOF'
#!/usr/bin/env bash
jq -cn --arg p "$PIN" '{Id: ("sha256:" + ("a" * 64)), RepoDigests: [$p], RepoTags: []}' >"$FAKE_DIR/objects/${PIN//\//_}"
EOF
  chmod +x -- "$FAKE_DIR/docker/pull/run"
  fake_reply -s 0 -- docker image rm
  run --separate-stderr env_of "$IMAGE" "$ID_A"
  assert_status 0
  [ "$output" = "$ID_A true ready" ]
  [[ "$stderr" == *"$TAG on this host has no record of its upload; it is not used"* ]]
  assert_called docker image rm --no-prune -- "$TAG"
}
