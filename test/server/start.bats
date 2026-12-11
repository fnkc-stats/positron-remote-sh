#!/usr/bin/env bats
# shellcheck disable=SC2154 # stderr is set by bats run --separate-stderr
# server/requests/start.sh through the gateway, with the fake docker: create, start of a stopped container,
# reconnect to a running one, refusals (image missing, architecture, Positron build, variant base, repository,
# ownership, provenance with the fake gh, admission), readiness with its log tail, removal of a container that did not become ready,
# hostile request fields, and the journal fields; update pending, replacement through the recovery container (set
# aside, put back on failure, removed once the new one is ready), recovery after an interrupted replacement,
# replacement-not-ready and discardReplacement, the stale predecessor of a ready replacement (server/lib/replace.sh).

bats_require_minimum_version 1.5.0

setup() {
  load '../helpers/common'
  load '../helpers/gateway'
  setup_gateway sleep
  fake_reply -- sleep
  # serve's copy of server/ finds the container scripts next to it, as in a release.
  cp -R -- "$REPO_ROOT/container" "$BATS_TEST_TMPDIR/container"
  LOCKS="$BATS_TEST_TMPDIR/locks"
  set_config --arg d "$LOCKS" --arg s "$BATS_TEST_TMPDIR/staging" \
    '.lockDir = $d | .imageStagingDir = $s | .requireProvenance = false | .skipExtensions = []'
  NAME=fnkcsh-alice-proj
  REPO=ghcr.io/fnkc-stats/r-env
  IMAGE="$REPO@sha256:$(printf 'd%.0s' {1..64})"
  VARIANT="$REPO@sha256:$(printf 'e%.0s' {1..64})"
  ID="sha256:$(printf 'a%.0s' {1..64})"
  VID="sha256:$(printf 'f%.0s' {1..64})"
  OLD_ID="sha256:$(printf 'b%.0s' {1..64})"
  OLD_PIN="$REPO@sha256:$(printf '3%.0s' {1..64})"
  CTR_ID="$(printf 'c%.0s' {1..64})"
  NET_ID="$(printf '9%.0s' {1..64})"
  REV="$(printf '1%.0s' {1..40})"
  PCOMMIT="$(printf '2%.0s' {1..40})"
  PVERSION=2026.07.1-5
  REPOSITORY=ssh://git@git.example.org/team/proj.git
  HOST_KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKeyForTests root@proj'
  export LOCKS

  fake_reply -o 'x86_64 8 33554432000' -- docker info
  # docker image inspect -- <ref>: $FAKE_DIR/objects/<ref with "/" as "_">, else "No such".
  mkdir -p -- "$FAKE_DIR/objects"
  script "$(fake_dir docker image inspect)" '
f="$FAKE_DIR/objects/${4//\//_}"
if [[ -f "$f" ]]; then jq -cs . "$f"; else echo "Error: No such object: $4" >&2; echo "[]"; exit 1; fi'
  image_on_host "$IMAGE" "$ID"
  # Volumes and the network exist and are the project's.
  script "$(fake_dir docker volume inspect)" '
jq -cn --arg n "$4" '"'"'[{Name: $n, Labels: {"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "proj"}}]'"'"
  fake_reply -o "$(jq -cn --arg id "$NET_ID" \
    '[{Id: $id, Name: "fnkcsh-alice-proj-net", Labels: {"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "proj"}}]')" \
    -- docker network inspect
  fake_reply -o "$CTR_ID" -- docker create
  fake_reply -- docker cp
  fake_reply -o '' -- docker ps
  # The checkout reader's helper: no checkout yet (exit 44) unless a test sets one (checkout_as).
  fake_reply -s 44 -- docker run
  fake_reply -o "$CTR_ID" -- docker start
  fake_reply -o "$HOST_KEY" -- docker exec -- "$CTR_ID" cat
  fake_reply -- docker exec -- "$CTR_ID" sh
  fake_reply -o 'entrypoint: sshd started' -- docker logs
  fake_reply -o "$CTR_ID" -- docker rm
  # No recovery container unless a test sets one (no_recovery, recovery_as).
  RECOVERY=fnkcsh.recovery.alice.proj
  NEW_ID="$(printf '7%.0s' {1..64})"
  no_recovery
  # No stale container unless a test sets one (stale_as).
  STALE=fnkcsh.stale.alice.proj
  STALE_ID="$(printf '5%.0s' {1..64})"
  fake_reply -e "Error: No such container: $STALE" -s 1 -- docker container inspect -- "$STALE"
  fake_reply -- docker rename
  fake_reply -o "$HOST_KEY" -- docker exec -- "$NEW_ID" cat
  fake_reply -- docker exec -- "$NEW_ID" sh
  fresh
}

no_recovery() {
  rm -rf -- "$FAKE_DIR/docker/container/inspect/--/$RECOVERY"
  fake_reply -e "Error: No such container: $RECOVERY" -s 1 -- docker container inspect -- "$RECOVERY"
}

# recovery_as <json>: every docker container inspect -- $RECOVERY answers it.
recovery_as() {
  rm -rf -- "$FAKE_DIR/docker/container/inspect/--/$RECOVERY"
  fake_reply -o "$1" -- docker container inspect -- "$RECOVERY"
}

# stale_as <json>: every docker container inspect -- $STALE answers it.
stale_as() {
  rm -rf -- "$FAKE_DIR/docker/container/inspect/--/$STALE"
  fake_reply -o "$1" -- docker container inspect -- "$STALE"
}

# rec [setup] [repository] [user]: docker container inspect output for the stopped recovery container $RECOVERY,
# the old container $CTR_ID set aside.
rec() {
  ctr false "${1-}" "$ID" "${2-}" "${3-}" "$CTR_ID" "/$RECOVERY"
}

# The calls, one verb (and its first argument after --) per line, for order checks.
call_order() {
  sed -nE 's/^docker (create|cp|start|rename|rm)( .*)?$/\1\2/p' "$FAKE_DIR/calls.log" |
    sed -E 's/^create .*/create/; s/^cp .*/cp/'
}

# fresh: a new call log, and no container until the first inspect; afterwards the one created, running.
fresh() {
  : >"$FAKE_DIR/calls.log"
  inspect_as "$(ctr true)"
  fake_reply -e "Error: No such container: $NAME" -s 1 -n 1 -- docker container inspect -- "$NAME"
}

set_config() {
  jq "$@" "$GW_CONFIG" >"$GW_CONFIG.new" && mv -- "$GW_CONFIG.new" "$GW_CONFIG"
}

# script <scenario dir> <body>: an executable run file for the fake.
script() {
  printf '#!/usr/bin/env bash\n%s\n' "$2" >"$1/run"
  chmod +x -- "$1/run"
}

# image_on_host <pin> <id> [arch] [labels-json]: Docker has the image pulled by its digest.
image_on_host() {
  local obj extra="${4-}"
  [[ -n "$extra" ]] || extra='{}'
  obj="$(jq -cn --arg id "$2" --arg pin "$1" --arg arch "${3:-amd64}" --arg v "$PVERSION" --arg c "$PCOMMIT" \
    --argjson extra "$extra" \
    '{Id: $id, RepoDigests: [$pin], RepoTags: [], Architecture: $arch,
      Config: {Labels: ({"positron.version": $v, "positron.commit": $c} + $extra)}}')"
  printf '%s\n' "$obj" >"$FAKE_DIR/objects/${1//\//_}"
  printf '%s\n' "$obj" >"$FAKE_DIR/objects/$2"
}

# ctr <running> [setup] [image id] [repository] [user] [container id] [name]: docker container inspect output for
# $NAME (by default the container $CTR_ID), created from the pin $IMAGE (or $CTR_PIN); with $CTR_MARK, its
# fnkcsh.provenance label.
ctr() {
  jq -cn --arg name "${7:-/$NAME}" --arg id "${6:-$CTR_ID}" --argjson running "$1" --arg setup "${2-}" \
    --arg image "${3:-$ID}" --arg repo "${4:-$REPOSITORY}" --arg user "${5:-alice}" --arg pin "${CTR_PIN:-$IMAGE}" \
    --arg mark "${CTR_MARK-}" '
    [{Name: $name, Id: $id, Image: $image, State: {Running: $running},
      Config: {Image: "ghcr.io/other/untrusted:latest", Env: ["PATH=/usr/bin", ("FNKC_IMAGE_DIGEST=" + $pin)],
        Labels: ({"fnkcsh.managed": "1", "fnkcsh.user": $user, "fnkcsh.project": "proj",
        "fnkcsh.repository": $repo, "fnkcsh.setup": $setup}
        + (if $mark == "" then {} else {"fnkcsh.provenance": $mark} end))}}]'
}

# inspect_as <json>: every docker container inspect -- $NAME answers it.
inspect_as() {
  rm -rf -- "$FAKE_DIR/docker/container/inspect/--/$NAME"
  fake_reply -o "$1" -- docker container inspect -- "$NAME"
}

# req [jq filter]: a valid StartRequest, changed by the filter.
req() {
  jq -cn --arg p proj --arg r "$REPOSITORY" --arg rev "$REV" --arg i "$IMAGE" --arg v "$PVERSION" --arg c "$PCOMMIT" \
    "{project: \$p, repository: \$r, revision: \$rev, image: \$i, positron: {version: \$v, commit: \$c},
      client: \"0.9.0\", sshPublicKey: \"ignored\", provenanceBundle: \"{}\"} | ${1:-.}"
}

start() {
  run --separate-stderr gateway 'agent start' <<<"$(req "${1-}")"
}

docker_verbs() {
  sed -nE 's/^docker ([a-z]+).*/\1/p' "$FAKE_DIR/calls.log" | sort -u | tr '\n' ' '
}

refute_docker_verb() {
  refute grep -qE "^docker ($1)( |\$)" "$FAKE_DIR/calls.log"
}

# setup_of_create: the fnkcsh.setup label of the docker create call.
setup_of_create() {
  grep -E '^docker create ' "$FAKE_DIR/calls.log" | grep -oE 'fnkcsh.setup=[0-9a-f]{64}' | head -n 1 | cut -d= -f2
}

# --- readiness health check -------------------------------------------------------------------------------------

# ready_health: start.sh's READY_HEALTH, the fixed string readiness runs in the container's sh
ready_health() {
  local line
  line="$(grep -E "^readonly READY_HEALTH='" -- "$REPO_ROOT/server/requests/start.sh")"
  [[ "$line" =~ ^readonly\ READY_HEALTH=\'([^\']+)\'$ ]]
  printf '%s' "${BASH_REMATCH[1]}"
}

# health <dir>: READY_HEALTH in sh with /run, /proc and /usr/sbin/sshd moved under <dir> (sshd -t: <dir>/sshd)
health() {
  local h
  h="$(ready_health)"
  h="${h//\/run\//$1/run/}"
  h="${h//\/proc\//$1/proc/}"
  h="${h//\/usr\/sbin\/sshd/$1/sshd}"
  run --separate-stderr sh -c "$h"
}

# sshd_t <status> [message]: the fake sshd -t
sshd_t() {
  printf '#!/bin/sh\n[ -z "%s" ] || echo "%s" >&2\nexit %s\n' "${2-}" "${2-}" "$1" >"$D/sshd"
  chmod +x "$D/sshd"
}

@test "readiness: the entrypoint's marker or an older entrypoint's running sshd, then sshd -t; nothing else passes" {
  D="$BATS_TEST_TMPDIR/ctr"
  mkdir -p "$D/run" "$D/proc/7" "$D/proc/8"
  sshd_t 0
  # A new container still setting up: no marker, no pid
  health "$D"
  assert_status 1
  [[ "$stderr" == 'the environment has not finished its setup' ]]
  # Set up (current entrypoint, no sshd listening)
  echo 1 >"$D/run/fnkc-ready"
  health "$D"
  assert_status 0
  # sshd -t refuses: not ready even with the marker, and its message is in the readiness log
  sshd_t 1 'sshd: no hostkeys available'
  health "$D"
  assert_status 1
  [[ "$stderr" == 'sshd: no hostkeys available' ]]
  sshd_t 0
  rm "$D/run/fnkc-ready"
  # A container still running an older entrypoint: the pid of its listening sshd
  echo sshd >"$D/proc/7/comm"
  echo 7 >"$D/run/fnkc-sshd.pid"
  health "$D"
  assert_status 0
  # A stale pid file from an earlier run: the pid is now another process, or none
  echo bash >"$D/proc/8/comm"
  echo 8 >"$D/run/fnkc-sshd.pid"
  health "$D"
  assert_status 1
  echo 9 >"$D/run/fnkc-sshd.pid"
  health "$D"
  assert_status 1
  [[ "$stderr" == 'the environment has not finished its setup' ]]
}

# --- create and start -------------------------------------------------------------------------------------------

@test "start: a new project is created, its scripts copied, admitted, started and ready" {
  start
  assert_status 0
  [[ "$(reply_field .result)" == "$(jq -cn --arg n "$NAME" --arg i "$IMAGE" --arg r "$REV" --arg k "$HOST_KEY" \
    '{container: $n, sshPort: 22, created: true, image: $i, revision: $r, hostKey: $k}')" ]]
  local create
  create="$(grep -E '^docker create ' "$FAKE_DIR/calls.log")"
  [[ "$create" == "docker create --label fnkcsh.setup="*" --label fnkcsh.revision=$REV --name $NAME "* ]]
  # The verified image ID and the inspected network ID, never the names.
  [[ "$create" == *" --network $NET_ID "* && "$create" == *" -- $ID" ]]
  [[ "$create" == *"SSH_PUBLIC_KEY=ssh-ed25519\\ AAAAC3NzaC1lZDI1NTE5AAAAIOfakeKeyForTestsOnly\\ alice@laptop"* ]]
  assert_called docker cp - "$CTR_ID:/"
  assert_called docker start -- "$CTR_ID"
  assert_called docker exec -- "$CTR_ID" sh -c "$(ready_health)"
  # Order: create, copy, admission (docker ps under the host lock), start; the checkout helper's leftover check
  # (docker ps -a --format) comes before all of them.
  [[ "$(grep -v '^docker ps -a --format' "$FAKE_DIR/calls.log" | sed -nE 's/^docker (create|cp|ps|start) .*/\1/p' |
    tr '\n' ' ')" == 'create cp ps start ' ]]
  refute_docker_verb 'rm|pull|volume create|network create'
  [[ -f "$LOCKS/project-alice-proj.kernel" && -f "$LOCKS/host.kernel" ]]
  local line
  line="$(journal_lines)"
  [[ "$line" == "fnkc-ctl-sh user.info user=alice from=203.0.113.5 command=start project=proj revision=$REV image=$IMAGE positron=$PVERSION client=0.9.0 running=$IMAGE created=true ms="*" result=ok ctl="* ]]
}

@test "start: a stopped container with the same setup is started again, not created" {
  start
  assert_status 0
  local setup
  setup="$(setup_of_create)"
  [[ -n "$setup" ]]
  : >"$FAKE_DIR/calls.log"
  inspect_as "$(ctr false "$setup")"
  fake_reply -o "$(ctr true "$setup")" -n 2 -- docker container inspect -- "$NAME"
  start
  assert_status 0
  [[ "$(reply_field .result.created)" == false ]]
  refute_docker_verb 'create|rm'
  assert_called docker cp - "$CTR_ID:/"
  assert_called docker start -- "$CTR_ID"
}

@test "start: a running unchanged container is reconnected to as it is" {
  start
  local setup
  setup="$(setup_of_create)"
  : >"$FAKE_DIR/calls.log"
  inspect_as "$(ctr true "$setup")"
  start
  assert_status 0
  [[ "$(reply_field .result.created)" == false && "$(reply_field .result.hostKey)" == "\"$HOST_KEY\"" ]]
  [[ "$(docker_verbs)" == 'container exec image info ps run volume ' ]]
}

# --- extensions volume (server/lib/extensions.sh, its own tests in extensions.bats) --------------------------------

EXT_VOL=fnkcsh-ext-alice-proj-x64-222222222222

# ext_helpers <state> [owner status]: docker run answers the extensions helpers (the state check prints <state>, the
# ownership step exits with [owner status]) and the checkout reader as before (no checkout, 44).
ext_helpers() {
  set_config '.skipExtensions = ["ms-python."]'
  printf '%s' "$1" >"$FAKE_DIR/ext-state"
  printf '%s' "${2:-0}" >"$FAKE_DIR/ext-owner"
  script "$(fake_dir docker run)" '
ext=0
for a; do [[ "$a" != fnkcsh.helper=ext ]] || ext=1; done
((ext)) || exit 44
for a; do
  case "$a" in
    "f=/ext/.fnkc-ctl;"*) cat -- "$FAKE_DIR/ext-state"; exit 0 ;;
    "chown 1000:1000 /ext"*) exit "$(cat -- "$FAKE_DIR/ext-owner")" ;;
  esac
done
exit 0'
}

# ext_calls: the extensions helpers' and the other lifecycle calls, one verb per line.
ext_calls() {
  sed -nE 's/^docker (run --rm --name fnkcsh\.ext\.|create |start |volume inspect -- fnkcsh-ext-).*$/\1/p' \
    "$FAKE_DIR/calls.log" | sed -E 's/^run .*/ext/; s/^volume .*/ext-volume/; s/ $//' | uniq | tr '\n' ' '
}

@test "start: with skipExtensions the extensions volume is checked before create and start; a reconnect runs no helper" {
  ext_helpers "$PVERSION;ms-python."
  start
  assert_status 0
  [[ "$(ext_calls)" == 'ext-volume ext create start ' ]]
  grep -qE "^docker run --rm --name fnkcsh\.ext\.alice\.proj\.[0-9a-f]{12} .* -v $EXT_VOL:/ext:ro --entrypoint sh $ID " \
    "$FAKE_DIR/calls.log"
  [ "$(grep -c '^docker run --rm --name fnkcsh\.ext\.' "$FAKE_DIR/calls.log")" -eq 1 ]
  # A stopped container: its volume ensured (labelled) and checked again before docker start
  local setup
  setup="$(setup_of_create)"
  : >"$FAKE_DIR/calls.log"
  inspect_as "$(ctr false "$setup")"
  fake_reply -o "$(ctr true "$setup")" -n 2 -- docker container inspect -- "$NAME"
  start
  assert_status 0
  [[ "$(ext_calls)" == 'ext-volume ext start ' ]]
  # Running and unchanged: no helper touches the live volume
  : >"$FAKE_DIR/calls.log"
  inspect_as "$(ctr true "$setup")"
  start
  assert_status 0
  refute grep -q 'fnkcsh\.ext\.' "$FAKE_DIR/calls.log"
}

@test "start: an extensions volume that cannot be given to the analyst fails the start before anything is created" {
  ext_helpers 'other' 125
  start
  assert_status 1
  [[ "$(reply_field .error)" == '"could not give the extensions volume to the analyst: exit status 125"' ]]
  [[ "$stderr" == *'Preparing Positron extensions for your containers'* ]]
  refute_docker_verb 'create|start'
}

@test "start: an extensions preparation that fails only warns; the container is created and started" {
  ext_helpers 'other'
  local d
  d="$(fake_dir docker run)"
  sed -i 's/^exit 0$/echo "could not install x.y" >\&2; exit 1/' "$d/run"
  start
  assert_status 0
  [[ "$(reply_field .result.created)" == true ]]
  [[ "$stderr" == *'Warning: could not prepare extensions: could not install x.y; starting without preparing'* ]]
  [[ "$(ext_calls)" == 'ext-volume ext create start ' ]]
}

# --- update pending ---------------------------------------------------------------------------------------------

@test "start: a running container of another setup is never replaced: reconnect as it is with updatePending" {
  inspect_as "$(ctr true 0000)"
  start
  assert_status 0
  [[ "$(reply_field .result)" == "$(jq -cn --arg n "$NAME" --arg i "$IMAGE" --arg r "$REV" --arg k "$HOST_KEY" \
    '{container: $n, sshPort: 22, created: false, image: $i, revision: $r, hostKey: $k, pinnedImage: $i,
      updatePending: true}')" ]]
  [[ "$stderr" == *'proj keeps running as it is: an environment or setup update waits until you stop it'* ]]
  refute_docker_verb 'create|cp|start|stop|rm|rename'
  local line
  line="$(journal_lines)"
  [[ "$line" == *" running=$IMAGE created=false updatePending=true "*"result=ok"*'warnings="proj keeps running'* ]]
}

@test "start: a new pin whose image is not on the host waits for the stop: no upload asked, the old pin runs" {
  rm -f -- "$FAKE_DIR/objects/"*
  image_on_host "$OLD_PIN" "$OLD_ID"
  inspect_as "$(CTR_PIN="$OLD_PIN" ctr true 0000 "$OLD_ID")"
  start
  assert_status 0
  [[ "$(reply_field '[.result.image, .result.pinnedImage, .result.updatePending]')" == "[\"$OLD_PIN\",\"$IMAGE\",true]" ]]
  refute_docker_verb 'create|cp|start|stop|rm|rename|pull'
}

@test "start: a running container with another Positron build's server is refused, not replaced" {
  image_on_host "$OLD_PIN" "$OLD_ID" amd64 "{\"positron.version\": \"2026.06.0-1\", \"positron.commit\": \"$(printf '4%.0s' {1..40})\"}"
  inspect_as "$(CTR_PIN="$OLD_PIN" ctr true 0000 "$OLD_ID")"
  start
  assert_status 1
  [[ "$(reply_field .error)" == "\"proj is running with the server of Positron 2026.06.0-1, not this computer's: stop it after saving work and finishing jobs, then reopen it from this Positron\"" ]]
  refute_docker_verb 'create|cp|start|stop|rm|rename|exec'
  # Its image gone from the host: the build is unknown, refused as well.
  rm -f -- "$FAKE_DIR/objects/"*
  start
  assert_status 1
  [[ "$(reply_field .error)" == *'server of Positron unknown, not'* ]]
}

# --- replacement of a stopped container -------------------------------------------------------------------------

# replacing: the stopped container $CTR_ID of another setup is under $NAME at the first inspect; the new one
# ($NEW_ID) after that, running unless $1 is false.
replacing() {
  inspect_as "$(ctr "${1:-true}" '' "$ID" '' '' "$NEW_ID")"
  fake_reply -o "$(ctr false 0000)" -n 1 -- docker container inspect -- "$NAME"
  fake_reply -o "$NEW_ID" -- docker create
  fake_reply -o "$NEW_ID" -- docker start
}

@test "start: a stopped container of another setup is set aside, replaced, and removed once the new one is ready" {
  replacing
  start
  assert_status 0
  [[ "$(reply_field .result.created)" == true ]]
  [[ "$(call_order | tr '\n' '|')" == "rename -- $CTR_ID $RECOVERY|create|cp|start -- $NEW_ID|rm -- $CTR_ID|" ]]
  [[ "$stderr" == *'Replacing the container of proj'* ]]
  refute_docker_verb 'stop|volume rm|volume prune'
}

@test "start: a replacement that fails readiness answers replacement-not-ready; the old container comes back" {
  replacing false
  # The third inspect is the one before renaming back: the name is free again.
  fake_reply -e "Error: No such container: $NAME" -s 1 -n 3 -- docker container inspect -- "$NAME"
  start
  assert_status 1
  [[ "$(reply_field .code)" == '"replacement-not-ready"' ]]
  [[ "$(jq -r .error <<<"$output")" == "the new environment of proj started but did not become ready: container failed to start: $NAME; last lines of its readiness log:"$'\n''entrypoint: sshd started' ]]
  [[ "$(call_order | tr '\n' '|')" == "rename -- $CTR_ID $RECOVERY|create|cp|start -- $NEW_ID|rm -f -- $NEW_ID|rename -- $CTR_ID $NAME|" ]]
}

@test "start: failures during a replacement put the old container back: create, admission" {
  replacing
  fake_reply -e "Error: No such container: $NAME" -s 1 -n 2 -- docker container inspect -- "$NAME"
  fake_reply -e 'Error response from daemon: Conflict' -s 1 -- docker create
  start
  assert_status 1
  [[ "$(call_order | tr '\n' '|')" == "rename -- $CTR_ID $RECOVERY|create|rename -- $CTR_ID $NAME|" ]]
  fresh
  rm -rf -- "$FAKE_DIR/docker/create"
  replacing
  fake_reply -e "Error: No such container: $NAME" -s 1 -n 2 -- docker container inspect -- "$NAME"
  set_config '.maxProjectsPerUser = 0'
  start
  assert_status 1
  [[ "$(reply_field .code)" == '"capacity"' ]]
  [[ "$(call_order | tr '\n' '|')" == "rename -- $CTR_ID $RECOVERY|create|cp|rm -f -- $NEW_ID|rename -- $CTR_ID $NAME|" ]]
}

@test "start: a name taken again before the rename back leaves the old container as the recovery one" {
  replacing false
  start
  assert_status 1
  [[ "$(reply_field .code)" == '"replacement-not-ready"' ]]
  refute grep -qF "docker rename -- $CTR_ID $NAME" "$FAKE_DIR/calls.log"
  [[ "$stderr" == *"Warning: the previous container stays as $RECOVERY: $NAME is taken"* ]]
  [[ "$(journal_lines)" == *"warnings=\"the previous container stays as $RECOVERY"* ]]
}

@test "start: failures in setting aside surface and nothing is created; provenance comes before it" {
  replacing
  fake_reply -e 'Error response from daemon: rename failed' -s 1 -- docker rename
  start
  assert_status 1
  refute_docker_verb 'create|cp|start|rm'
  fresh
  proven
  replacing
  fake_reply -e 'Error: signer mismatch' -s 1 -- gh attestation verify
  start_proof
  assert_status 1
  [[ "$(reply_field .code)" == '"provenance-refused"' ]]
  # the stopped container has no mark: its volume is not read with an unverified image either
  refute_docker_verb 'run|rename|create|cp|start|rm'
}

@test "start: with requireProvenance a replacement is verified first, then set aside and created" {
  proven
  replacing
  start_proof
  assert_status 0
  local order
  # the checkout helper too runs only after the proof verified the image (the old container has no mark)
  order="$(sed -nE 's/^(gh attestation|docker run|docker rename|docker create) .*/\1/p' "$FAKE_DIR/calls.log" |
    tr '\n' '|')"
  [[ "$order" == 'gh attestation|docker run|docker rename|docker create|' ]]
  [[ "$(grep -E '^docker run ' "$FAKE_DIR/calls.log")" == *" --entrypoint sh -- $ID -c "* ]]
  [[ -f "$MARK" ]]
}

@test "start: a recovery container that appears before setting aside is refused, never overwritten" {
  replacing
  recovery_as "$(rec)"
  fake_reply -e "Error: No such container: $RECOVERY" -s 1 -n 1 -- docker container inspect -- "$RECOVERY"
  start
  assert_status 1
  [[ "$(reply_field .error)" == "\"previous recovery container exists: $RECOVERY; ask the administrator to inspect it\"" ]]
  refute_docker_verb 'rename|create|cp|start|rm'
}

@test "start: a predecessor that cannot be removed is renamed to the stale name with a warning; the replacement stays" {
  replacing
  fake_reply -e 'Error response from daemon: removal in progress' -s 1 -- docker rm -- "$CTR_ID"
  fake_reply -o "$(rec 0000)" -- docker container inspect -- "$CTR_ID"
  start
  assert_status 0
  [[ "$stderr" == *"could not remove the replaced container (docker failed with exit code 1 (details in the server journal)); it stays stopped as $STALE until the next start removes it"* ]]
  [[ "$(call_order | tr '\n' '|')" == "rename -- $CTR_ID $RECOVERY|create|cp|start -- $NEW_ID|rm -- $CTR_ID|rename -- $CTR_ID $STALE|" ]]
  refute grep -qF "docker rm -f" "$FAKE_DIR/calls.log"
  # The rename fails too: it stays as the recovery container and the warning says what to do.
  fresh
  replacing
  fake_reply -e 'Error response from daemon: removal in progress' -s 1 -- docker rm -- "$CTR_ID"
  fake_reply -e 'Error response from daemon: Conflict' -s 1 -- docker rename -- "$CTR_ID" "$STALE"
  start
  assert_status 0
  [[ "$stderr" == *"could not remove the replaced container $RECOVERY (docker failed with exit code 1 (details in the server journal)), nor rename it to $STALE (docker failed with exit code 1 (details in the server journal)); ask the administrator to remove $RECOVERY before the project is stopped"* ]]
  refute grep -qF "docker rename -- $CTR_ID $NAME" "$FAKE_DIR/calls.log"
  # Gone after all (a lost acknowledgement): no warning, no rename.
  fresh
  rm -rf -- "$FAKE_DIR/docker/rename"
  fake_reply -- docker rename
  replacing
  rm -rf -- "$FAKE_DIR/docker/container/inspect/--/$CTR_ID"
  fake_reply -e "Error: No such container: $CTR_ID" -s 1 -- docker container inspect -- "$CTR_ID"
  start
  assert_status 0
  [[ "$stderr" != *'could not remove'* ]]
  refute grep -qF "docker rename -- $CTR_ID $STALE" "$FAKE_DIR/calls.log"
}

# --- the stale predecessor of a ready replacement ---------------------------------------------------------------

@test "start: a stale container is removed (without -f) and the stopped replacement started as it is" {
  local setup
  setup="$(setup_label)"
  : >"$FAKE_DIR/calls.log"
  inspect_as "$(ctr true "$setup")"
  fake_reply -o "$(ctr false "$setup")" -n 1 -- docker container inspect -- "$NAME"
  stale_as "$(ctr false 0000 "$OLD_ID" '' '' "$STALE_ID" "/$STALE")"
  start
  assert_status 0
  [[ "$(reply_field .result.created)" == false ]]
  [[ "$(call_order | tr '\n' '|')" == "rm -- $STALE_ID|cp|start -- $CTR_ID|" ]]
  refute_docker_verb 'rename|create|volume rm|volume prune'
}

@test "start: a stale container that cannot be removed only warns; the replacement is still started" {
  local setup
  setup="$(setup_label)"
  : >"$FAKE_DIR/calls.log"
  inspect_as "$(ctr true "$setup")"
  fake_reply -o "$(ctr false "$setup")" -n 1 -- docker container inspect -- "$NAME"
  stale_as "$(ctr false 0000 "$OLD_ID" '' '' "$STALE_ID" "/$STALE")"
  fake_reply -e 'Error response from daemon: removal in progress' -s 1 -- docker rm -- "$STALE_ID"
  start
  assert_status 0
  [[ "$stderr" == *"could not remove the replaced container $STALE (docker failed with exit code 1 (details in the server journal)); the next start tries again"* ]]
  [[ "$(journal_lines)" == *"could not remove the replaced container $STALE"* ]]
  [[ "$(call_order | tr '\n' '|')" == "rm -- $STALE_ID|cp|start -- $CTR_ID|" ]]
}

@test "start: a container under the stale name of another user or with spoofed labels is refused, never touched" {
  stale_as "$(ctr false '' "$OLD_ID" '' bob "$STALE_ID" "/$STALE")"
  start
  assert_status 1
  [[ "$(reply_field .error)" == "\"refusing container not owned by this user/project: $STALE\"" ]]
  refute_docker_verb 'rm|rename|create|cp|start'
}

# --- recovery after an interrupted replacement ------------------------------------------------------------------

# setup_label: the fnkcsh.setup label a start creates the container with.
setup_label() {
  start
  assert_status 0
  setup_of_create
}

@test "start: a recovery container without a container under the name is renamed back and started" {
  local setup
  setup="$(setup_label)"
  : >"$FAKE_DIR/calls.log"
  inspect_as "$(ctr true "$setup")"
  fake_reply -e "Error: No such container: $NAME" -s 1 -n 1 -- docker container inspect -- "$NAME"
  fake_reply -o "$(ctr false "$setup")" -n 2 -- docker container inspect -- "$NAME"
  recovery_as "$(rec "$setup")"
  start
  assert_status 0
  [[ "$(reply_field .result.created)" == false ]]
  [[ "$(call_order | tr '\n' '|')" == "rename -- $CTR_ID $NAME|cp|start -- $CTR_ID|" ]]
}

@test "start: an unstarted replacement is removed (without -f) and the recovery container renamed back" {
  local setup
  setup="$(setup_label)"
  : >"$FAKE_DIR/calls.log"
  inspect_as "$(ctr true "$setup")"
  fake_reply -o "$(ctr false '' "$ID" '' '' "$NEW_ID")" -n 1 -- docker container inspect -- "$NAME"
  fake_reply -o "$(ctr false "$setup")" -n 2 -- docker container inspect -- "$NAME"
  recovery_as "$(rec "$setup")"
  start
  assert_status 0
  [[ "$(call_order | tr '\n' '|')" == "rm -- $NEW_ID|rename -- $CTR_ID $NAME|cp|start -- $CTR_ID|" ]]
  refute_docker_verb 'volume rm|volume prune'
}

@test "start: a running replacement that passes readiness stays and the recovery container goes, discard or not" {
  local setup
  setup="$(setup_label)"
  : >"$FAKE_DIR/calls.log"
  inspect_as "$(ctr true "$setup" "$ID" '' '' "$NEW_ID")"
  recovery_as "$(rec "$setup")"
  start '.discardReplacement = true'
  assert_status 0
  [[ "$(reply_field .result.created)" == false ]]
  [[ "$(call_order | tr '\n' '|')" == "rm -- $CTR_ID|" ]]
}

# not_ready_replacement: a running replacement $NEW_ID under the name that never passes readiness; once it is
# removed (docker rm -f), the container created afresh ($FRESH_ID) answers.
not_ready_replacement() {
  FRESH_ID="$(printf '6%.0s' {1..64})"
  ctr true '' "$ID" '' '' "$NEW_ID" >"$FAKE_DIR/before.json"
  ctr true '' "$ID" '' '' "$FRESH_ID" >"$FAKE_DIR/after.json"
  rm -rf -- "$FAKE_DIR/docker/container/inspect/--/$NAME"
  script "$(fake_dir docker container inspect -- "$NAME")" "
if grep -q '^docker rm -f -- $NEW_ID\$' \"\$FAKE_DIR/calls.log\"; then cat \"\$FAKE_DIR/after.json\"; else cat \"\$FAKE_DIR/before.json\"; fi"
  fake_reply -e 'sshd: no hostkeys available' -s 1 -- docker exec -- "$NEW_ID" sh
  fake_reply -o "$HOST_KEY" -- docker exec -- "$FRESH_ID" cat
  fake_reply -- docker exec -- "$FRESH_ID" sh
  fake_reply -o "$FRESH_ID" -- docker create
  fake_reply -o "$FRESH_ID" -- docker start
  recovery_as "$(rec 0000)"
}

@test "start: a running replacement that fails readiness answers replacement-not-ready and nothing is removed" {
  not_ready_replacement
  start
  assert_status 1
  [[ "$(reply_field .code)" == '"replacement-not-ready"' ]]
  [[ "$(jq -r .error <<<"$output")" == "the new environment of proj started but did not become ready: container host key was not initialized: $NAME; last lines of its readiness log:"$'\n'"sshd: no hostkeys available"* ]]
  refute_docker_verb 'rm|rename|create|cp|start|stop'
}

@test "start: discardReplacement removes the unready replacement, creates afresh, then removes the recovery container" {
  not_ready_replacement
  start '.discardReplacement = true'
  assert_status 0
  [[ "$(reply_field .result.created)" == true ]]
  [[ "$(call_order | tr '\n' '|')" == "rm -f -- $NEW_ID|create|cp|start -- $FRESH_ID|rm -- $CTR_ID|" ]]
  [[ "$stderr" == *'Discarding the replacement container of proj'* ]]
  refute_docker_verb 'rename|volume rm|volume prune'
  # Only true discards: a string is ignored.
  fresh
  not_ready_replacement
  start '.discardReplacement = "true"'
  assert_status 1
  [[ "$(reply_field .code)" == '"replacement-not-ready"' ]]
}

@test "start: a second failure after the discard ends the start; the recovery container stays" {
  not_ready_replacement
  fake_reply -e 'sshd: still broken' -s 1 -- docker exec -- "$FRESH_ID" sh
  start '.discardReplacement = true'
  assert_status 1
  [[ "$(reply_field .code)" == '"replacement-not-ready"' ]]
  [[ "$(call_order | tr '\n' '|')" == "rm -f -- $NEW_ID|create|cp|start -- $FRESH_ID|rm -f -- $FRESH_ID|" ]]
  refute grep -qF "docker rm -- $CTR_ID" "$FAKE_DIR/calls.log"
}

@test "start: a recovery container of another user or with spoofed labels is refused, never touched" {
  recovery_as "$(rec '' '' bob)"
  start
  assert_status 1
  [[ "$(reply_field .error)" == "\"refusing container not owned by this user/project: $RECOVERY\"" ]]
  refute_docker_verb 'rm|rename|create|cp|start'
}

# --- refusals ---------------------------------------------------------------------------------------------------

@test "start: an image not on the host answers image-missing with the image and the host's architecture" {
  rm -f -- "$FAKE_DIR/objects/"*
  start
  assert_status 1
  [[ "$(reply_field '{code, imageMissing}')" == "{\"code\":\"image-missing\",\"imageMissing\":{\"image\":\"$IMAGE\",\"arch\":\"x64\"}}" ]]
  refute_docker_verb 'create|cp|start|volume create|network'
  [[ "$(journal_lines)" == *' result=error code=image-missing '* ]]
}

@test "start: a failed image pull is recorded in the request journal warnings" {
  rm -f -- "$FAKE_DIR/objects/"*
  set_config '.pullImages = true'
  fake_reply -e 'registry unavailable' -s 1 -- docker pull -q --
  start
  assert_status 1
  [[ "$(reply_field .code)" == '"image-missing"' ]]
  local line
  line="$(journal_lines | grep ' command=start ')"
  [[ "$line" == *'warnings='*"could not pull $IMAGE"*'it will be sent from your computer'* ]]
}

@test "start: an image of another architecture, or for another Positron build, is refused before any create" {
  image_on_host "$IMAGE" "$ID" arm64
  start
  assert_status 1
  [[ "$(reply_field .error)" == '"project image architecture arm64 does not match server architecture x64; use an image built for x64"' ]]
  image_on_host "$IMAGE" "$ID" amd64 '{"positron.commit": "3333333333333333333333333333333333333333"}'
  start
  assert_status 1
  [[ "$(reply_field .error)" == *"this project's image is built for Positron $PVERSION (333333333333), but this computer has Positron $PVERSION (222222222222)"* ]]
  refute_docker_verb 'create|cp|start'
}

@test "start: a positronImage runs when built on the pin and reports pinnedImage; another base is refused" {
  image_on_host "$VARIANT" "$VID" amd64 "$(jq -cn --arg i "$IMAGE" '{"r-env.base": $i}')"
  start "$(printf '.positronImage = {image: "%s"}' "$VARIANT")"
  assert_status 0
  [[ "$(reply_field '[.result.image, .result.pinnedImage]')" == "[\"$VARIANT\",\"$IMAGE\"]" ]]
  [[ "$(grep -E '^docker create ' "$FAKE_DIR/calls.log")" == *" -- $VID" ]]
  fresh
  image_on_host "$VARIANT" "$VID" amd64 '{"r-env.base": "other"}'
  start "$(printf '.positronImage = {image: "%s"}' "$VARIANT")"
  assert_status 1
  [[ "$(reply_field .error)" == "\"$VARIANT is not built on $IMAGE (its r-env.base label is 'other'): it would not run the project's environment\"" ]]
  refute_docker_verb 'create'
}

@test "start: a container of another repository, another user or with spoofed labels is refused, never touched" {
  local c i=0
  local -a why=("\"project proj on this host is ssh://git@git.example.org/other/proj.git, not $REPOSITORY\"")
  why+=("\"refusing container not owned by this user/project: $NAME\"")
  why+=("${why[1]}" "${why[1]}")
  for c in "$(ctr true '' "$ID" ssh://git@git.example.org/other/proj.git)" "$(ctr true '' "$ID" "$REPOSITORY" bob)" \
    "$(ctr true | jq -c '.[0].Config.Labels |= del(."fnkcsh.managed")')" \
    "$(ctr true | jq -c '.[0].Name = "/fnkcsh-alice-proj.b"')"; do
    : >"$FAKE_DIR/calls.log"
    inspect_as "$c"
    start
    assert_status 1
    [[ "$(reply_field .error)" == "${why[i]}" ]]
    refute_docker_verb 'create|cp|start|exec|rm|stop'
    i=$((i + 1))
  done
}

@test "start: refusals written in the libraries reach the reply: an image without its digest, a restored volume" {
  # Docker's image under the pin does not carry the pinned digest (image_on_host).
  local obj="$FAKE_DIR/objects/${IMAGE//\//_}"
  jq -c '.RepoDigests = []' "$obj" >"$BATS_TEST_TMPDIR/o" && mv -- "$BATS_TEST_TMPDIR/o" "$obj"
  start
  assert_status 1
  [[ "$(reply_field .error)" == "\"Docker's image for $IMAGE does not carry that digest; refusing it\"" ]]
  refute_docker_verb 'create|cp|start'
  # The data volume holds a restored archive (_container_restored in ensure_volumes).
  fresh
  image_on_host "$IMAGE" "$ID"
  script "$(fake_dir docker volume inspect)" '
jq -cn --arg n "$4" '"'"'[{Name: $n, Labels: ({"fnkcsh.managed": "1", "fnkcsh.user": "alice", "fnkcsh.project": "proj"}
  + (if $n == "fnkcsh-alice-proj-data" then {"fnkcsh.restore": "2026-11-30"} else {} end))}]'"'"
  start
  assert_status 1
  [[ "$(reply_field .error)" == '"refusing volume fnkcsh-alice-proj-data: it holds a restored archive (label fnkcsh.restore), not the project'"'"'s own data; ask an administrator to inspect and remove it (docs/operations.md, restore)"' ]]
  refute_docker_verb 'create|cp|start'
}

# proven: requireProvenance with a verifiedDir and a trust root; $IMAGE becomes the digest of a manifest whose
# base64 text start_proof sends as provenanceSubject (with provenanceBundle $P_BUNDLE); gh attestation verify passes.
proven() {
  VERIFIED="$BATS_TEST_TMPDIR/verified"
  set_config --arg v "$VERIFIED" '.requireProvenance = true | .verifiedDir = $v'
  printf '{"mediaType":"application/vnd.dev.sigstore.trustedroot+json;version=0.1"}\n' >"$GW_ROOT_FILE"
  printf '{"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[]}' >"$BATS_TEST_TMPDIR/manifest"
  local hex
  hex="$(sha256sum <"$BATS_TEST_TMPDIR/manifest")"
  hex="${hex%% *}"
  IMAGE="$REPO@sha256:$hex"
  MARK="$VERIFIED/$hex"
  image_on_host "$IMAGE" "$ID"
  P_SUBJECT="$(base64 <"$BATS_TEST_TMPDIR/manifest" | tr -d '\n')"
  P_BUNDLE="$(printf '{"mediaType":"%s"}' application/vnd.dev.sigstore.bundle.v0.3+json)"
  export P_SUBJECT P_BUNDLE
  fake_reply -- gh attestation verify
}

# start_proof [jq filter]: start with the proof in the request, then the filter.
start_proof() {
  start ".provenanceBundle = \$ENV.P_BUNDLE | .provenanceSubject = \$ENV.P_SUBJECT | ${1:-.}"
}

@test "start: with requireProvenance a verified proof lets the container be created; the digest is remembered" {
  proven
  start_proof
  assert_status 0
  [[ "$(reply_field .result.created)" == true ]]
  [[ "$(fake_calls gh)" == 'gh attestation verify '* ]]
  [[ "$(fake_calls gh)" == *' --repo=fnkc-stats/positron-remote '* ]]
  [[ "$(cat -- "$MARK")" == 'fnkc-stats/positron-remote|.github/workflows/positron.yml|refs/heads/main' ]]
  grep -E '^docker create ' "$FAKE_DIR/calls.log" | grep -qF "fnkcsh.provenance=$IMAGE"
  # a remembered digest needs neither the proof nor gh
  fresh
  start
  assert_status 0
  refute_called gh
  grep -q "^docker create " "$FAKE_DIR/calls.log"
}

@test "start: with requireProvenance an unverified image is refused with provenance-refused before any create" {
  proven
  fake_reply -e $'Loaded 1 attestation\nError: \e[31msigner mismatch\e[0m' -s 1 -- gh attestation verify
  start_proof
  assert_status 1
  [[ "$(reply_field .code)" == '"provenance-refused"' ]]
  [[ "$(reply_field .error)" == "\"image provenance verification failed for $IMAGE: Error: ?[31msigner mismatch?[0m (the server's trust root was last refreshed "* ]]
  [[ ! -e "$MARK" ]]
  # the project volume exists: its checkout is never read with the unverified image
  refute_docker_verb 'run|create|cp|start|volume create|network'
  # a manifest that is not the pinned digest is refused before gh
  fresh
  start '.provenanceBundle = $ENV.P_BUNDLE | .provenanceSubject = "bm90IHRoZSBtYW5pZmVzdA=="'
  assert_status 1
  [[ "$(reply_field .code)" == '"provenance-refused"' ]]
  [[ "$(reply_field .error)" == "\"the manifest sent for $IMAGE does not match its digest; refusing to start\"" ]]
  refute_called gh
  refute_docker_verb 'create|cp|start|volume create|network'
}

@test "start: with requireProvenance a missing or hostile proof is refused without a code and without gh" {
  proven
  local filter
  for filter in 'del(.provenanceBundle, .provenanceSubject)' '.provenanceSubject = 42' \
    '.provenanceBundle = {"a": 1}' 'del(.provenanceSubject)'; do
    fresh
    start_proof "$filter"
    assert_status 1
    [[ "$(reply_field .ok)" == false ]]
    [[ "$(reply_field .code)" == null ]]
    [[ "$(reply_field .error)" == *"for $IMAGE; refusing to start (update FNKC Projects on your computer)\"" ]]
    refute_called gh
    refute_docker_verb 'run|create|cp|start|volume create|network'
  done
}

@test "start: with requireProvenance an existing unchanged container needs no proof, stopped or running" {
  proven
  start_proof
  assert_status 0
  local setup CTR_MARK="$IMAGE|fnkc-stats/positron-remote|.github/workflows/positron.yml"
  setup="$(setup_of_create)"
  [[ -n "$setup" ]]
  # the mark is gone (e.g. verifiedDir cleared): the container was verified when it was created
  rm -f -- "$MARK"
  : >"$FAKE_DIR/calls.log"
  inspect_as "$(ctr false "$setup")"
  fake_reply -o "$(ctr true "$setup")" -n 2 -- docker container inspect -- "$NAME"
  start
  assert_status 0
  [[ "$(reply_field .result.created)" == false ]]
  assert_called docker start -- "$CTR_ID"
  : >"$FAKE_DIR/calls.log"
  inspect_as "$(ctr true "$setup")"
  start
  assert_status 0
  [[ "$(reply_field .result.created)" == false ]]
  refute_called gh
  refute_docker_verb 'create|rename'
}

@test "start: with requireProvenance a marked container's own image reads the checkout; its pin is still found" {
  proven
  image_on_host "$OLD_PIN" "$OLD_ID"
  image_on_host "$VARIANT" "$VID" amd64 "$(jq -cn --arg i "$IMAGE" '{"r-env.base": $i}')"
  local CTR_MARK="$OLD_PIN|fnkc-stats/positron-remote|.github/workflows/positron.yml"
  inspect_as "$(CTR_PIN="$OLD_PIN" ctr false 0000 "$OLD_ID")"
  checkout_as "$REPOSITORY" "$REV" "$OLD_PIN"
  # the requested image has not been verified here: the stopped container's verified image reads the checkout
  start_proof "$(printf '.positronImage = {image: "%s"}' "$VARIANT")"
  assert_status 1
  [[ "$(reply_field '[.code, .checkoutPins]')" == "[\"checkout-pins\",\"$OLD_PIN\"]" ]]
  [[ "$(grep -E '^docker run ' "$FAKE_DIR/calls.log")" == *" --entrypoint sh -- $OLD_ID -c "* ]]
  refute_called gh
  refute_docker_verb 'create|cp|start|rename'
  # a mark of another policy is not current: the request's proof decides, before the helper
  fresh
  CTR_MARK="$OLD_PIN|other/repo|.github/workflows/positron.yml"
  inspect_as "$(CTR_PIN="$OLD_PIN" ctr false 0000 "$OLD_ID")"
  fake_reply -e 'Error: signer mismatch' -s 1 -- gh attestation verify
  start_proof "$(printf '.positronImage = {image: "%s"}' "$VARIANT")"
  assert_status 1
  [[ "$(reply_field .code)" == '"provenance-refused"' ]]
  refute_docker_verb 'run|create|cp|start|rename'
}

@test "start: with requireProvenance a running container without a mark and without the image is refused, unread" {
  proven
  rm -f -- "$FAKE_DIR/objects/"*
  image_on_host "$OLD_PIN" "$OLD_ID"
  inspect_as "$(CTR_PIN="$OLD_PIN" ctr true 0000 "$OLD_ID")"
  checkout_as "$REPOSITORY" "$REV" "$IMAGE"
  start_proof
  assert_status 1
  [[ "$(reply_field .error)" == '"project has no current verified-image mark; stop and reopen it to verify provenance"' ]]
  refute_called gh
  refute_docker_verb 'run|create|cp|start|stop|rm|rename'
  # with its mark it is read with its own image and reconnected to with the update pending
  fresh
  local CTR_MARK="$OLD_PIN|fnkc-stats/positron-remote|.github/workflows/positron.yml"
  inspect_as "$(CTR_PIN="$OLD_PIN" ctr true 0000 "$OLD_ID")"
  start_proof
  assert_status 0
  [[ "$(reply_field '[.result.image, .result.updatePending]')" == "[\"$OLD_PIN\",true]" ]]
  [[ "$(grep -E '^docker run ' "$FAKE_DIR/calls.log")" == *" --entrypoint sh -- $OLD_ID -c "* ]]
  refute_called gh
}

@test "start: admission refuses with its code and the container just created is removed, never its volumes" {
  set_config '.maxProjectsPerUser = 0'
  start
  assert_status 1
  [[ "$(reply_field .code)" == '"capacity"' ]]
  refute_docker_verb start
  assert_called docker rm -f -- "$CTR_ID"
  refute_docker_verb 'volume rm|volume prune'
}

@test "start: docker failures surface: create, copy, start" {
  fake_reply -e 'Error response from daemon: Conflict' -s 1 -- docker create
  start
  assert_status 1
  [[ "$(reply_field .error)" == '"docker create: docker failed with exit code 1 (details in the server journal)"' ]]
  [[ "$output$stderr" != *Conflict* ]]
  refute_docker_verb 'cp|start|rm'
  fresh
  rm -rf -- "$FAKE_DIR/docker/create"
  fake_reply -o "$CTR_ID" -- docker create
  fake_reply -e 'Error: No such container' -s 1 -- docker cp
  start
  assert_status 1
  [[ "$(reply_field .error)" == '"docker cp: docker failed with exit code 1 (details in the server journal)"' ]]
  refute_docker_verb start
  assert_called docker rm -f -- "$CTR_ID"
  fresh
  rm -rf -- "$FAKE_DIR/docker/cp"
  fake_reply -- docker cp
  fake_reply -e 'Error response from daemon: OCI runtime create failed' -s 1 -- docker start
  start
  assert_status 1
  [[ "$(reply_field .error)" == '"docker start: docker failed with exit code 1 (details in the server journal)"' ]]
  [[ "$output$stderr" != *OCI* ]]
  assert_called docker rm -f -- "$CTR_ID"
  refute_docker_verb exec
}

@test "start: Docker's address pools used up answers capacity and names the setting; docker's words stay in the journal" {
  rm -rf -- "$FAKE_DIR/docker/network"
  fake_reply -e 'Error response from daemon: network fnkcsh-alice-proj-net not found' -s 1 -- docker network inspect
  fake_reply -e 'Error response from daemon: all predefined address pools have been fully subnetted' -s 1 \
    -- docker network create
  start
  assert_status 1
  [[ "$(reply_field .code)" == '"capacity"' ]]
  [[ "$(reply_field .error)" == *'Docker has no free address range'*'default-address-pools'* ]]
  [[ "$output$stderr" != *subnetted* ]]
  [[ "$(journal_lines)" == *'fully subnetted'* ]]
  refute_docker_verb 'create|cp|start'
}

# --- readiness --------------------------------------------------------------------------------------------------

@test "start: a container that never passes readiness fails after 30 checks with the log tail and is removed" {
  fake_reply -e 'sshd: no hostkeys available' -s 1 -- docker exec -- "$CTR_ID" sh
  printf 'line one\n\033[31mred\033[0m\r\n\001bell\n' >"$(fake_dir docker logs)/stdout"
  start
  assert_status 1
  [[ "$(reply_field .error)" == "\"container host key was not initialized: $NAME; last lines of its readiness log:\\nsshd: no hostkeys available\\nline one\\nred\\nbell\"" ]]
  [[ "$(grep -c '^docker exec -- .* sh -c ' "$FAKE_DIR/calls.log")" == 30 ]]
  [[ "$(fake_calls sleep | wc -l)" == 30 ]]
  assert_called docker logs --tail 20 -- "$CTR_ID"
  assert_called docker rm -f -- "$CTR_ID"
}

@test "start: Docker's own errors in the readiness checks go to the journal once, the container's own text stays (R99)" {
  fake_reply -e 'Error response from daemon: container secret-key is paused' -s 1 -- docker exec -- "$CTR_ID" cat
  fake_reply -e 'OCI runtime exec failed: /var/lib/docker/secret-health' -s 126 -- docker exec -- "$CTR_ID" sh
  printf 'entrypoint: sshd started\n' >"$(fake_dir docker logs)/stdout"
  start
  assert_status 1
  [[ "$(reply_field .error)" == "\"container host key was not initialized: $NAME; last lines of its readiness log:\\ndocker failed with exit code 1 (details in the server journal)\\ndocker failed with exit code 126 (details in the server journal)\\nentrypoint: sshd started\"" ]]
  [[ "$output" != *secret* ]]
  local line
  line="$(journal_lines | tail -1)"
  [[ "$line" == *'docker: Error response from daemon: container secret-key is paused | docker: OCI runtime exec failed: /var/lib/docker/secret-health'* ]]
  [[ "$(grep -o 'secret-key' <<<"$line" | wc -l | tr -d ' ')" == 1 ]]
  # The container's own message on a plain failure is shown as before.
  fake_reply -e 'cat: /etc/ssh/ssh_host_ed25519_key.pub: No such file' -s 1 -- docker exec -- "$CTR_ID" cat
  fake_reply -e 'sshd: no hostkeys available' -s 1 -- docker exec -- "$CTR_ID" sh
  start
  [[ "$(reply_field .error)" == "\"container host key was not initialized: $NAME; last lines of its readiness log:\\ncat: /etc/ssh/ssh_host_ed25519_key.pub: No such file\\nsshd: no hostkeys available\\nentrypoint: sshd started\"" ]]
}

@test "start: readiness passes on a later check" {
  fake_reply -s 1 -e 'cat: /etc/ssh/ssh_host_ed25519_key.pub: No such file' -n 1 -- docker exec -- "$CTR_ID" cat
  fake_reply -s 1 -n 1 -- docker exec -- "$CTR_ID" sh
  start
  assert_status 0
  [[ "$(fake_calls sleep | wc -l)" == 1 ]]
  refute_docker_verb rm
}

@test "start: a container that stops is not ready at once; the log tail is cut to 4000 characters" {
  # Call 1: none yet; the readiness inspect after docker start sees it stopped.
  inspect_as "$(ctr false)"
  fake_reply -e "Error: No such container: $NAME" -s 1 -n 1 -- docker container inspect -- "$NAME"
  awk 'BEGIN { for (i = 0; i < 300; i++) printf "log line %04d xxxxxxxxxxxxxxxxxxxx\n", i }' >"$(fake_dir docker logs)/stdout"
  start
  assert_status 1
  local error
  error="$(jq -r .error <<<"$output")"
  [[ "$error" == "container failed to start: $NAME; last lines of its readiness log:"$'\n'"…"* ]]
  local tail="${error#*$'\n'}"
  [[ "${#tail}" == 4001 && "$error" == *'log line 0299 xxxxxxxxxxxxxxxxxxxx' ]]
  refute_docker_verb exec
  assert_called docker rm -f -- "$CTR_ID"
}

@test "start: a host key that is not an SSH key is refused and the container removed" {
  fake_reply -o 'not a key; $(id)' -- docker exec -- "$CTR_ID" cat
  start
  assert_status 1
  [[ "$(reply_field .error)" == *'not an SSH public key'* ]]
  assert_called docker rm -f -- "$CTR_ID"
}

# --- the request itself -----------------------------------------------------------------------------------------

@test "start: hostile or invalid request fields are refused before any docker call" {
  local f
  for f in '.project = "other"' '.project = "-rf"' '.project = "../x"' '.project = 1' 'del(.project)' \
    '.repository = "ssh://h/a/../proj"' '.repository = "file:///proj"' '.repository = "ssh://h/x;id/proj"' \
    '.revision = "HEAD"' '.revision = "\(.revision)\n"' '.image = "ghcr.io/fnkc-stats/r-env:latest"' \
    '.image = "ghcr.io/evil/r-env@sha256:'"$(printf 'd%.0s' {1..64})"'"' 'del(.image)' \
    '.positron = "2026.07.1-5"' '.positron.version = "x"' '.positron.commit = "\u0000"' \
    '.positronImage = null' '.positronImage = {image: "ghcr.io/evil/x@sha256:'"$(printf 'e%.0s' {1..64})"'"}'; do
    start "$f"
    assert_status 1
    [[ "$(reply_field .ok)" == false && "$(reply_field 'has("code")')" == false &&
    "$(reply_field .error)" != '"start: expected a JSON request on stdin"' ]] || {
      echo "accepted: $f -> $output" >&2
      return 1
    }
  done
  local body
  for body in '[]' '"start"' '{"project":"proj"} {"project":"proj"}' 'not json'; do
    run --separate-stderr gateway 'agent start' <<<"$body"
    assert_status 1
    [[ "$(reply_field .error)" == '"start: expected a JSON request on stdin"' ]]
  done
  refute_called docker
}

@test "start: messages for the request fields come from the gateway patterns" {
  start '.project = "other"'
  [[ "$(reply_field .error)" == '"project name does not match repository"' ]]
  start '.image = "ghcr.io/evil/r-env@sha256:'"$(printf 'd%.0s' {1..64})"'"'
  [[ "$(reply_field .error)" == *'image not allowed on this host: ghcr.io/evil/r-env@sha256:'* ]]
  start '.positron.version = "x"'
  [[ "$(reply_field .error)" == "\"not a Positron version: 'x' (expected something like 2026.07.1-5)\"" ]]
}

@test "start: the journal keeps the raw request fields of a refused start" {
  start '.revision = "HEAD" | .client = "0.9.0 beta"'
  assert_status 1
  [[ "$(journal_lines)" == "fnkc-ctl-sh user.warning user=alice from=203.0.113.5 command=start project=proj revision=HEAD image=$IMAGE positron=$PVERSION client=\"0.9.0 beta\" ms="*' result=error error="not a Positron commit: '"'"'HEAD'"'"'"'* ]]
}

@test "start: unknown fields and sshPublicKey are ignored; the key is the enrolled one" {
  start '.sshPublicKey = "ssh-ed25519 AAAAevil mallory" | .future = {x: 1}'
  assert_status 0
  refute grep -q 'mallory' "$FAKE_DIR/calls.log"
}

@test "start: a key removed while the start runs (offboarding) stops it under the host lock, before docker start" {
  rm -rf -- "$FAKE_DIR/docker/cp"
  script "$(fake_dir docker cp)" "rm -f -- $(printf '%q' "$GW_KEYS/alice.pub")"
  start
  assert_status 1
  [[ "$(reply_field .error)" == "\"no SSH key for user 'alice' on this host\"" ]]
  refute_docker_verb 'start|ps -aq'
  assert_called docker rm -f -- "$CTR_ID"
}

# --- the existing checkout (server/lib/checkout.sh) ----------------------------------------------------------------

# checkout_as <repository> <revision> <image>: the checkout reader's helper prints that checkout.
checkout_as() {
  rm -rf -- "$FAKE_DIR/docker/run"
  fake_reply -o "$(printf '%s\n%s\n{"image": "%s"}' "$1" "$2" "$3")" -- docker run
}

@test "start: the checkout's revision and pin take precedence over the request's" {
  local rev2
  rev2="$(printf '4%.0s' {1..40})"
  image_on_host "$OLD_PIN" "$OLD_ID"
  checkout_as "$REPOSITORY" "$rev2" "$OLD_PIN"
  start
  assert_status 0
  [[ "$(reply_field '[.result.image, .result.revision]')" == "[\"$OLD_PIN\",\"$rev2\"]" ]]
  local create
  create="$(grep -E '^docker create ' "$FAKE_DIR/calls.log")"
  [[ "$create" == *" --label fnkcsh.revision=$rev2 "* && "$create" == *" -- $OLD_ID" ]]
  # Read with the request's resolved image ID, the volume read-only, in a helper without network.
  local read
  read="$(grep -E '^docker run ' "$FAKE_DIR/calls.log")"
  [[ "$read" == *" --network none "* && "$read" == *" -v fnkcsh-alice-proj-project:/work:ro "* ]]
  [[ "$read" == *" --entrypoint sh -- $ID -c "* ]]
}

@test "start: a positronImage whose pin the checkout does not share answers checkout-pins" {
  image_on_host "$VARIANT" "$VID" amd64 "$(jq -cn --arg i "$IMAGE" '{"r-env.base": $i}')"
  checkout_as "$REPOSITORY" "$REV" "$OLD_PIN"
  start "$(printf '.positronImage = {image: "%s"}' "$VARIANT")"
  assert_status 1
  [[ "$(reply_field '[.code, .checkoutPins, .error]')" == "[\"checkout-pins\",\"$OLD_PIN\",\"the checkout on the host pins $OLD_PIN\"]" ]]
  refute_docker_verb 'create|cp|start|volume create'
}

@test "start: a checkout of another repository, or one that cannot be read, fails before any create" {
  checkout_as 'ssh://git@git.example.org/other/proj.git' "$REV" "$IMAGE"
  start
  assert_status 1
  [[ "$(reply_field .error)" == '"the checkout of proj on this host belongs to another repository (ssh://git@git.example.org/other/proj.git)"' ]]
  refute_docker_verb 'create|cp|start|volume create'
  fresh
  rm -rf -- "$FAKE_DIR/docker/run"
  fake_reply -o '@@fnkc:checkout-error git: broken' -e 'Error response from daemon: storage unavailable' -s 45 -- docker run
  start
  assert_status 1
  [[ "$(reply_field .error)" == '"cannot read existing checkout: git: broken"' ]]
  [[ "$output$stderr" != *'storage unavailable'* ]]
  journal_lines | tail -1 | grep -qF 'docker: Error response from daemon: storage unavailable'
  refute_docker_verb 'create|cp|start|volume create'
}

@test "start: a running container whose new pin is not on the host has its checkout read with its own image" {
  rm -f -- "$FAKE_DIR/objects/"*
  image_on_host "$OLD_PIN" "$OLD_ID"
  inspect_as "$(CTR_PIN="$OLD_PIN" ctr true 0000 "$OLD_ID")"
  checkout_as "$REPOSITORY" "$REV" "$IMAGE"
  start
  assert_status 0
  [[ "$(reply_field '[.result.image, .result.pinnedImage, .result.updatePending]')" == "[\"$OLD_PIN\",\"$IMAGE\",true]" ]]
  [[ "$(grep -E '^docker run ' "$FAKE_DIR/calls.log")" == *" --entrypoint sh -- $OLD_ID -c "* ]]
  refute_docker_verb 'create|cp|start|stop|rm|rename|pull'
}
