#!/usr/bin/env bash
# start: open the user's project, creating or starting its container, and answer StartResult once its sshd is ready
# (docs/spec.md «Requests», «StartRequest», «Lifecycle»; ported from positron-remote src/agent.ts startLocked, ready,
# readinessLog, src/protocol.ts StartRequest, StartResult, src/journal.ts startFields).
#
# stdin: one StartRequest object (serve.sh hands it over as FNKC_STDIN_FILE, at most 2 MiB, no NUL bytes). Every
# value is checked against its gateway pattern (grammar.sh, images.sh images_check) before any Docker call; unknown
# fields are ignored, sshPublicKey too (the key is the one enrolled on this host).
#
# Under the project lock, in this order:
#   1. the container under the project's name, if any, must be the user's (own_object) and of this repository;
#      a recovery container left by an interrupted replacement (replace.sh) is dealt with first: with no container
#      under the name, or a stopped one (an unstarted replacement, removed without its volumes), it is renamed back;
#      with a running one, that replacement must pass readiness before the recovery container is removed. One that
#      does not is answered with code replacement-not-ready and its readiness log, unless the request carries
#      discardReplacement: true (discard-replacement-v1), which removes it (never its volumes) and creates the
#      container afresh; the recovery container then stays until a start succeeds. Before that, the stale container
#      (fnkcsh.stale.<user>.<project>: a ready replacement's predecessor that could not be removed) is removed; a
#      failure only warns, and the container under the project's name is started as it is;
#   2. the image to run (the pinned image, or positronImage.image with its r-env.base label equal to the pin) is
#      resolved by images_environment (images.sh): missing → code image-missing with {image, arch} (unless the
#      container runs and the host has no such image at all: step 4); then the existing checkout is read
#      (checkout.sh checkout_read) only with an image accepted under the active policy (checkout_helper): without
#      requireProvenance that image ID, or the running container's own; with it, that image ID when its digest passed
#      verification here, else the container's own when it carries the current verified-image mark, else that image
#      ID once the request's proof verifies it (refused as in step 5 before any helper runs). A checkout of another
#      repository is
#      refused, and its revision and pinned image take precedence over the request's (a positronImage request whose
#      pin the checkout does not share → code checkout-pins with checkoutPins, so the client chooses for that pin);
#      a changed pin is resolved again. The host's and the image's architecture must agree and the image must serve
#      the client's Positron build (check_positron);
#   3. the create arguments and their setup checksum (container.sh): an existing container whose setup or image ID
#      differs is "changed";
#   4. a running container is never replaced: unchanged, it is reconnected to as it is; changed, or without its
#      pinned image on the host, start_pending reconnects to it with updatePending: true if it serves the client's
#      Positron build (else a refusal asking to stop and reopen); the update waits for an explicit stop;
#   5. provenance before any create (requireProvenance; provenance.sh provenance_verify with the request's proof:
#      code provenance-refused, none for a missing proof); only then is a stopped changed container set aside under
#      the recovery name (replace.sh), so that the new one is created under the project's name;
#   6. volumes, the extensions volume prepared (extensions.sh; not for a reconnect), network, docker create (new
#      container), the container scripts copied into the stopped container,
#      then under the host lock the key recheck, admission (capacity.sh, codes quota and capacity) and docker start;
#   7. readiness: up to READY_CHECKS checks READY_POLL_SECONDS apart (the container runs, its host key can be read,
#      its entrypoint finished the setup and `sshd -t` passes); a failure ends with the tail of the container's log.
# A container this request created and that did not become ready is removed again (never its volumes), and a container
# set aside goes back under the project's name. Readiness is the commit point of a replacement: only then is its
# predecessor removed (or, failing that, renamed to the stale name). A replacement that fails readiness answers code
# replacement-not-ready.
#
# StartResult: {container, sshPort: 22, created, image, revision, hostKey} and pinnedImage (the pin) when a
# positronImage runs; with an update pending, image is what the container runs, pinnedImage the request's pin and
# updatePending true. sshPort is 22: connect streams through `docker exec … sshd -i` and nothing is published
# (docs/spec.md «connect»).
#
# project-locks-v1: under the project lock; explicit-snapshot-v1: the container scripts (snapshot.R) copied on start.
# resumable-init-v1: a ready initialization (.fnkc-init/ready) counts as the checkout (step 2), so an interrupted
# clone resumes with its own repository and revision (container/fnkc-projects.sh init).
# image-provenance-v1: provenance_verify before any create or replacement (step 5).
# fnkc-capabilities: explicit-snapshot-v1 project-locks-v1 discard-replacement-v1 image-provenance-v1 resumable-init-v1
source "$FNKC_LIB/request.sh"
# shellcheck source=server/lib/keys.sh
source "$FNKC_LIB/keys.sh"
# shellcheck source=server/lib/lock.sh
source "$FNKC_LIB/lock.sh"
# shellcheck source=server/lib/images.sh
source "$FNKC_LIB/images.sh"
# shellcheck source=server/lib/container.sh
source "$FNKC_LIB/container.sh"
# shellcheck source=server/lib/extensions.sh
source "$FNKC_LIB/extensions.sh"
# shellcheck source=server/lib/replace.sh
source "$FNKC_LIB/replace.sh"
# shellcheck source=server/lib/checkout.sh
source "$FNKC_LIB/checkout.sh"

# Readiness (agent.ts READY_CHECKS, readyPollMs, READY_LOG_LINES, READY_LOG_CHARS).
readonly READY_CHECKS=30 READY_POLL_SECONDS=0.2 READY_LOG_LINES=20 READY_LOG_CHARS=4000
# The label positron-remote's env/positron.Dockerfile gives a Positron variant: the environment image it is built on.
readonly IMAGE_LABEL_BASE=r-env.base
# The health check inside the container: a fixed string, no input in it. The entrypoint marks the end of its setup
# with /run/fnkc-ready and runs no sshd (connect starts `sshd -i`); a container still running an older entrypoint
# has no marker but the pid of its listening sshd in /run/fnkc-sshd.pid, which counts only while that pid is an
# sshd (a stale file left from an earlier run must not pass). Then sshd's configuration and host keys must be valid.
# shellcheck disable=SC2016 # expanded by the container's sh, not here
readonly READY_HEALTH='{ [ -e /run/fnkc-ready ] || grep -qx sshd "/proc/$(cat /run/fnkc-sshd.pid 2>/dev/null)/comm" 2>/dev/null || { echo "the environment has not finished its setup" >&2; false; }; } && /usr/sbin/sshd -t'
readonly ID_RE='[0-9a-f]{64}' IMAGE_ID_RE='sha256:[0-9a-f]{64}'

# --- helpers ----------------------------------------------------------------------------------------------------

# repository_name <repository>: the last path part without .git (repository.ts repositoryName).
repository_name() {
  local name="${1##*/}"
  name="${name##*:}"
  printf '%s' "${name%.git}"
}

# check_value <kind> <value>: the value passes its gateway pattern, else the pattern's message is the reply.
check_value() {
  grammar_value "$1" "$2" || fail "$GRAMMAR_ERROR"
}

# clean_log: printable text only (readinessLog clean): no terminal escapes, carriage returns or control characters
# other than tab and newline.
clean_log() {
  local LC_ALL=C
  sed -E $'s/\e\\[[0-9;?]*[ -/]*[@-~]//g' | tr -d '\000-\010\013-\037\177'
}

# readiness_log <checks>: "; last lines of its readiness log:\n…" or nothing (agent.ts readinessLog).
readiness_log() {
  local checks="$1" logs='' text part
  docker_capture -t 10 -- logs --tail "$READY_LOG_LINES" -- "$id"
  if ((DOCKER_STATUS == 0)); then logs="$(printf '%s\n%s' "$DOCKER_OUT" "$DOCKER_ERR" | clean_log)"; fi
  checks="$(printf '%s' "$checks" | clean_log)"
  text=''
  for part in "$checks" "$logs"; do
    part="${part#"${part%%[![:space:]]*}"}"
    part="${part%"${part##*[![:space:]]}"}"
    [[ -z "$part" ]] || text+="${text:+$'\n'}$part"
  done
  [[ -n "$text" ]] || return 0
  if ((${#text} > READY_LOG_CHARS)); then text="…${text: -READY_LOG_CHARS}"; fi
  printf '; last lines of its readiness log:\n%s' "$text"
}

# ready_checks <key status> <key stderr> <health status> <health stderr>: what the last failed checks said, for the
# readiness log: the container's own messages, Docker's errors through docker_exec_why (journal only, R99). Run once
# when readiness ends, so that a Docker error is journaled once, not on every check.
ready_checks() {
  local checks=''
  if (($1 != 0)); then checks="$(docker_exec_why "$1" "$2")"; fi
  if (($3 != 0)); then checks+="${checks:+$'\n'}$(docker_exec_why "$3" "$4")"; fi
  printf '%s' "$checks"
}

# ready_check: wait until the container $id serves SSH; sets HOST_KEY, else READY_ERR to what failed with the
# readiness log (agent.ts ready, NotReady). Returns 0 either way, so that errexit stays on inside.
ready_check() {
  local i json running cur key_out key_status=0 key_err='' health_status=0 health_err=''
  HOST_KEY='' READY_ERR=''
  for ((i = 0; i < READY_CHECKS; i++)); do
    json="$(own_object container "$FNKC_USER" "$project" "$name")"
    running=false cur=''
    if [[ -n "$json" ]]; then
      running="$(jq -r '.[0].State.Running == true' <<<"$json")"
      cur="$(jq -r '.[0].Id // "" | strings' <<<"$json")"
    fi
    # Another container under the name (replaced meanwhile) counts as not running: it is never the one checked.
    if [[ "$running" != true || "$cur" != "$id" ]]; then
      READY_ERR="container failed to start: $name$(readiness_log "$(ready_checks "$key_status" "$key_err" "$health_status" "$health_err")")"
      return 0
    fi
    docker_capture -- exec -- "$id" cat /etc/ssh/ssh_host_ed25519_key.pub
    key_status=$DOCKER_STATUS key_out="$DOCKER_OUT" key_err="$DOCKER_ERR"
    docker_capture -- exec -- "$id" sh -c "$READY_HEALTH"
    health_status=$DOCKER_STATUS health_err="$DOCKER_ERR"
    if ((key_status == 0 && health_status == 0)); then
      key_out="${key_out#"${key_out%%[![:space:]]*}"}"
      key_out="${key_out%"${key_out##*[![:space:]]}"}"
      check_value sshkey "$key_out"
      HOST_KEY="$key_out"
      return 0
    fi
    sleep "$READY_POLL_SECONDS"
  done
  READY_ERR="container host key was not initialized: $name$(readiness_log "$(ready_checks "$key_status" "$key_err" "$health_status" "$health_err")")"
}

# ready: ready_check, or the request fails with its error; a replacement (its predecessor waits under the recovery
# name) with code replacement-not-ready, so that the client can offer Discard and retry (agent.ts replacementNotReady).
ready() {
  ready_check
  [[ -n "$READY_ERR" ]] || return 0
  [[ -z "$predecessor" ]] || not_ready
  fail "$READY_ERR"
}

not_ready() {
  fail_code replacement-not-ready "the new environment of $project started but did not become ready: $READY_ERR"
}

# admit_and_start: under the host lock. The key again (an offboarding may have run since the request began), then
# admission and docker start of the checked container ID.
admit_and_start() {
  if ! enrolled_key "$FNKC_KEYS_DIR" "$FNKC_USER" || [[ "$GRAMMAR_VALUE" != "$key" ]]; then
    fail "no SSH key for user '$FNKC_USER' on this host"
  fi
  capacity_admit "$FNKC_USER" "$HOST_MEMORY"
  docker_ok -- start -- "$id" >/dev/null
}

# inspect_project: the container under the project's name (own_object), checked to be of this repository; sets c
# (its inspect JSON, empty when none), id, running and running_id (its image ID while it runs).
inspect_project() {
  local label
  c="$(own_object container "$FNKC_USER" "$project" "$name")"
  id='' running=false running_id=''
  [[ -n "$c" ]] || return 0
  label="$(jq -r --arg k "$LABEL_REPOSITORY" '.[0].Config.Labels // {} | .[$k] // "" | strings' <<<"$c")"
  [[ "$label" == "$repository" ]] || fail "project $project on this host is $label, not $repository"
  id="$(jq -r '.[0].Id // "" | strings' <<<"$c")"
  is_match "$ID_RE" "$id" 64 || die "cannot inspect container: unexpected ID from docker"
  running="$(jq -r '.[0].State.Running == true' <<<"$c")"
  if [[ "$running" == true ]]; then
    running_id="$(jq -r '.[0].Image // "" | strings' <<<"$c")"
    is_match "$IMAGE_ID_RE" "$running_id" 71 || die "cannot inspect container: unexpected image ID from docker"
  fi
}

# recover: first the stale container of an earlier replacement whose predecessor could not be removed (replace.sh;
# a failure only warns), then a recovery container left by an interrupted replacement (agent.ts startLocked).
# predecessor stays set only after a discard: the recovery container then stays until this start succeeds.
recover() {
  replace_remove_stale "$FNKC_USER" "$project"
  replace_recovery "$FNKC_USER" "$project"
  predecessor="$REPLACE_RECOVERY_ID"
  [[ -n "$predecessor" ]] || return 0
  if [[ "$running" == true ]]; then
    # Neither side of an interrupted replacement goes before the new one passes readiness.
    ready_check
    if [[ -z "$READY_ERR" ]]; then
      replace_remove_predecessor "$FNKC_USER" "$project" "$predecessor"
      predecessor=''
      return 0
    fi
    [[ "$discard" == true ]] || not_ready
    # Discard and retry (the user chose it after replacement-not-ready): the replacement that still does not pass
    # readiness never served anyone, so it goes (never its volumes) and the container is created afresh. The
    # recovery container stays as it is for operators until a start succeeds; there is no rollback to it.
    warn "Discarding the replacement container of $project that does not pass readiness; starting it afresh (the project files are kept)"
    docker_ok -- rm -f -- "$id" >/dev/null
    c='' id='' running=false running_id=''
    return 0
  fi
  # An unstarted replacement goes (never its volumes) and the old container comes back under the project's name.
  [[ -z "$c" ]] || docker_ok -- rm -- "$id" >/dev/null
  replace_rename "$FNKC_USER" "$project" "$predecessor" "$name"
  predecessor=''
  inspect_project
}

# start_pending: the running container no longer matches what this start would set up (a new pin, fnkc-ctl assets,
# key or limits), or its new image is not on this host: it is never replaced under running work. The client connects
# to it as it is and is told that the update waits for an explicit stop. Only if it serves the client's Positron
# build: Remote SSH would otherwise try to download a server (agent.ts connectPending).
start_pending() {
  local built='' bv='' bc='' runs
  docker_capture -- image inspect -- "$running_id"
  if ((DOCKER_STATUS == 0)); then
    built="$(jq -r '.[0].Config.Labels // {}
      | [(.["positron.version"] | strings) // "", (.["positron.commit"] | strings) // ""] | join(" ")' \
      <<<"$DOCKER_OUT" 2>/dev/null)" || built=''
  fi
  read -r bv bc <<<"$built" || true
  is_match "${FNKC_RE[version]}" "${bv-}" 64 || bv=unknown
  if [[ "${bc-}" != "$commit" ]]; then
    local why="$project is running with the server of Positron $bv, not this computer's:"
    fail "$why stop it after saving work and finishing jobs, then reopen it from this Positron"
  fi
  # The pin it was created from (FNKC_IMAGE_DIGEST), else its Config.Image (docker.ts pinnedImageOf).
  runs="$(jq -r '.[0] | (((.Config.Env // []) | map(strings | select(startswith("FNKC_IMAGE_DIGEST="))) | first
    | ltrimstr("FNKC_IMAGE_DIGEST=")) // (.Config.Image | strings) // "")' <<<"$c")"
  is_match "${FNKC_RE[image]}" "$runs" "${FNKC_MAX[image]}" || die "cannot inspect container: unexpected image of $name"
  warn "$project keeps running as it is: an environment or setup update waits until you stop it"
  ready
  journal_set running "$runs" created false updatePending true
  jq -cn --arg container "$name" --arg image "$runs" --arg revision "$revision" --arg hostKey "$HOST_KEY" \
    --arg pin "$image" '{container: $container, sshPort: 22, created: false, image: $image, revision: $revision,
      hostKey: $hostKey, pinnedImage: $pin, updatePending: true}'
  exit 0
}

# cleanup: on any exit before readiness, a container this request created goes again (never its volumes), and the
# container set aside for it goes back under the project's name.
created=false committed=false renamed=false id='' predecessor='' HOST_KEY='' READY_ERR=''
cleanup() {
  [[ "$committed" != true ]] || return 0
  if [[ "$created" == true && -n "$id" ]]; then
    docker_capture -- rm -f -- "$id"
    ((DOCKER_STATUS == 0)) || log warning "could not remove the container that did not become ready: $(_docker_why)"
  fi
  if [[ "$renamed" == true ]]; then replace_restore "$FNKC_USER" "$project" "$predecessor"; fi
}
on_exit cleanup

# --- the request ------------------------------------------------------------------------------------------------

[[ -n "${FNKC_STDIN_FILE:-}" && -f "$FNKC_STDIN_FILE" ]] || fail 'start: expected a JSON request on stdin'
fields_file="$FNKC_REQ_DIR/start-fields"
# One object; its fields as strings ("" for anything else), NUL bytes from \u0000 escapes replaced, each ending in a
# NUL byte: ok, project, repository, revision, image, positron version, positron commit, has positronImage, its
# image, client, discardReplacement true. Only checked values are used below; the raw ones go to the journal (startFields).
# shellcheck disable=SC2016 # a jq program, not shell
jq -j -s '
  def s: if type == "string" then gsub("\u0000"; "?") else "" end;
  if length == 1 and (.[0] | type) == "object" then
    .[0] | ["1", (.project | s), (.repository | s), (.revision | s), (.image | s),
      ((.positron | objects | .version) // null | s), ((.positron | objects | .commit) // null | s),
      (if has("positronImage") then "1" else "0" end), ((.positronImage | objects | .image) // null | s),
      (.client | s), (if .discardReplacement == true then "1" else "0" end)]
  else ["0"] end
  | map(. + "\u0000") | add' <"$FNKC_STDIN_FILE" >"$fields_file" 2>/dev/null ||
  fail 'start: expected a JSON request on stdin'
mapfile -d '' -t f <"$fields_file"
[[ "${f[0]-}" == 1 && ${#f[@]} == 11 ]] || fail 'start: expected a JSON request on stdin'
journal_set project "${f[1]}" revision "${f[3]}" image "${f[4]}" positron "${f[5]}" client "${f[9]}"

check_value project "${f[1]}"
project="$GRAMMAR_VALUE"
check_value repository "${f[2]}"
repository="$GRAMMAR_VALUE"
[[ "$(repository_name "$repository")" == "$project" ]] || fail 'project name does not match repository'
check_value commit "${f[3]}"
revision="$GRAMMAR_VALUE"
images_check "${f[4]}"
image="${f[4]}"
variant=''
if [[ "${f[7]}" == 1 ]]; then
  images_check "${f[8]}"
  variant="${f[8]}"
fi
check_value version "${f[5]}"
version="$GRAMMAR_VALUE"
check_value commit "${f[6]}"
commit="$GRAMMAR_VALUE"
enrolled_key "$FNKC_KEYS_DIR" "$FNKC_USER" || fail "no SSH key for user '$FNKC_USER' on this host"
key="$GRAMMAR_VALUE"
run="${variant:-$image}"
discard=false
[[ "${f[10]}" != 1 ]] || discard=true

name="$(project_container "$FNKC_USER" "$project")"
lock_acquire "$(project_lock "$FNKC_USER" "$project")"

inspect_project
recover

container_host
# Docker's immutable ID of the image to run, never a tag that could be moved (images.sh). With a variant the pinned
# environment itself is not needed on this host.
# environment: images_environment, then image-missing unless a running container waits for an image this host does
# not have at all (it is never replaced: the update waits, not an upload).
environment() {
  images_environment "$run" "$running_id"
  [[ -n "$ENV_ID" || ("$running" == true && "$IMAGE_STATE" == absent) ]] ||
    fail_image_missing "environment image $run ($HOST_ARCH) is not on this host yet" "$run" "$HOST_ARCH"
}
environment

# verify_provenance: provenance_verify of the image to run with the request's proof, or the refusal (provenance-refused,
# or no code for a missing or oversized proof: an old client).
verify_provenance() {
  provenance_verify "$run" "$FNKC_STDIN_FILE"
  if [[ "$PROVENANCE_OK" != true ]]; then
    if [[ -n "$PROVENANCE_CODE" ]]; then fail_code "$PROVENANCE_CODE" "$PROVENANCE_ERROR"; fi
    fail "$PROVENANCE_ERROR"
  fi
}

# checkout_helper: sets helper_id, the image ID the checkout helper runs, accepted under the active policy
# (provenance.sh); the helper mounts the user's volume. Without requireProvenance: the image just resolved, else the
# running container's own, which adds no code the project did not already run. With it: the image just resolved when
# its digest passed verification on this host, else the container's own when it carries the current verified-image
# mark, else the image just resolved once the request's proof verifies it; a running container with neither is refused.
checkout_helper() {
  local own
  helper_id=''
  if [[ "$CFG_REQUIRE_PROVENANCE" != true ]]; then
    helper_id="${ENV_ID:-$running_id}"
    return 0
  fi
  if [[ -n "$ENV_ID" && "$ENV_TRUSTED" == true ]]; then
    provenance_verified "$run"
    if [[ "$PROVENANCE_OK" == true ]]; then
      helper_id="$ENV_ID"
      return 0
    fi
  fi
  if [[ -n "$c" ]]; then
    provenance_container_marked "$c"
    if [[ "$PROVENANCE_OK" == true ]]; then
      own="$(jq -r '.[0].Image // "" | strings' <<<"$c")"
      is_match "$IMAGE_ID_RE" "$own" 71 || die "cannot inspect container: unexpected image ID from docker"
      helper_id="$own"
      return 0
    fi
  fi
  # Only a running container keeps an untrusted or absent image (environment); without a mark it was never verified.
  if [[ -z "$ENV_ID" || "$ENV_TRUSTED" != true ]]; then
    fail 'project has no current verified-image mark; stop and reopen it to verify provenance'
  fi
  verify_provenance
  helper_id="$ENV_ID"
}

# The existing checkout (also a ready initialization) takes precedence over the request.
checkout_helper
checkout_file="$FNKC_REQ_DIR/checkout"
checkout_read "$FNKC_USER" "$project" "$helper_id" "$FNKC_REQ_DIR" "$repository" >"$checkout_file"
if [[ -s "$checkout_file" ]]; then
  revision="$(jq -r '.revision' <"$checkout_file")"
  pinned="$(jq -r '.image' <"$checkout_file")"
  # The client chose the Positron image for the environment it read; the checkout pins another one: choose for that.
  [[ -z "$variant" || "$pinned" == "$image" ]] || fail_checkout_pins "the checkout on the host pins $pinned" "$pinned"
  if [[ "$pinned" != "$image" ]]; then
    image="$pinned" run="$pinned"
    environment
  fi
fi
[[ -n "$ENV_ID" ]] || start_pending

docker_capture -- image inspect -- "$ENV_ID"
((DOCKER_STATUS == 0)) || refuse "cannot inspect image: $(_docker_why)"
img="$DOCKER_OUT"
jq -e 'type == "array" and length == 1 and (.[0] | type) == "object"' <<<"$img" >/dev/null 2>&1 ||
  die "cannot inspect image: unexpected output from docker"
arch="$(image_arch "$img")"
[[ "$arch" == "$HOST_ARCH" ]] || fail "project image architecture $arch does not match server architecture $HOST_ARCH; use an image built for $HOST_ARCH"
if [[ -n "$variant" ]]; then
  base="$(jq -r --arg k "$IMAGE_LABEL_BASE" '.[0].Config.Labels // {} | .[$k] // "" | strings' <<<"$img")"
  if [[ "$base" != "$image" ]]; then
    fail "$variant is not built on $image (its $IMAGE_LABEL_BASE label is '$base'): it would not run the project's environment"
  fi
fi
check_positron "$img" "$run" "$version" "$commit"

ext="$(extensions_volume "$FNKC_USER" "$project" "$arch" "$commit")"
create_args "$FNKC_USER" "$project" "$repository" "$run" "$arch" "$key" "$ext" "$HOST_CPUS"
setup="$(container_setup "$ENV_ID")"

# start_action: what this start does with the project's container (c, running) and the setup it would give it
# (setup, ENV_ID); sets action to one of
#   create     there is no container: one is created and started
#   start      a stopped container of this setup: started as it is
#   replace    a stopped container of another setup: set aside, a new one created and started
#   reconnect  a running container of this setup: the client connects to it
#   pending    a running container of another setup: never replaced under running work (start_pending)
start_action() {
  local have
  if [[ -z "$c" ]]; then
    action=create
    return 0
  fi
  have="$(jq -r --arg k "$LABEL_SETUP" '[(.[0].Config.Labels // {} | .[$k] // "" | strings), (.[0].Image // "" | strings)]
    | join(" ")' <<<"$c")"
  case "$running:$have" in
    "true:$setup $ENV_ID") action=reconnect ;;
    true:*) action=pending ;;
    "false:$setup $ENV_ID") action=start ;;
    *) action=replace ;;
  esac
}
start_action
[[ "$action" != pending ]] || start_pending
# Past this point a container is created or started from ENV_ID unless it runs unchanged: that needs an image this
# host trusts. The running container's unrecorded image is reconnected to only.
if [[ "$ENV_TRUSTED" != true && "$action" != reconnect ]]; then
  fail_image_missing "environment image $run ($HOST_ARCH) is not on this host yet" "$run" "$HOST_ARCH"
fi
# Provenance before any container is created from the image and before a stopped one is set aside for a replacement
# (an existing one was verified when it was created, and connect checks its mark): the request's proof
# (provenanceBundle, provenanceSubject) unless the digest passed before (provenance.sh). A missing or oversized proof
# (an old client) has no code.
if [[ "$action" == create || "$action" == replace ]]; then verify_provenance; fi
if [[ "$action" == replace ]]; then
  # A stopped container of another setup: set aside under the recovery name until its replacement is ready. After
  # recover a recovery container is left only by a failed removal (warned) or by someone else.
  recovery="$(recovery_container "$FNKC_USER" "$project")"
  replace_recovery "$FNKC_USER" "$project"
  [[ -z "$REPLACE_RECOVERY_ID" ]] || fail "previous recovery container exists: $recovery; ask the administrator to inspect it"
  info "Replacing the container of $project: its setup changed (the project files are kept)"
  replace_rename "$FNKC_USER" "$project" "$id" "$recovery"
  predecessor="$id" renamed=true c='' id=''
fi

if [[ "$action" == create || "$action" == replace ]]; then
  ensure_volumes "$FNKC_USER" "$project" "$(project_volume "$FNKC_USER" "$project" project)" \
    "$(project_volume "$FNKC_USER" "$project" data)" "$(project_volume "$FNKC_USER" "$project" library)" "$ext"
elif [[ "$action" == start ]]; then
  # The helpers mount it by name: one removed meanwhile is created again with the project's labels.
  ensure_volumes "$FNKC_USER" "$project" "$ext"
fi
# Only before a container starts (new, replaced or stopped): a running one keeps its server's extensions as they are,
# and a reconnect never waits for the helpers or touches the live volume.
if [[ "$action" != reconnect ]]; then
  prepare_extensions "$FNKC_USER" "$project" "$ENV_ID" "$arch" "$ext" "$version" "$commit"
fi
if [[ "$action" == create || "$action" == replace ]]; then
  network_id="$(ensure_network "$FNKC_USER" "$project")"
  info "Creating the container of $project"
  id="$(create_container "$setup" "$revision" "$ENV_ID" "$network_id")"
  created=true
fi
if [[ "$action" != reconnect ]]; then
  # On every start of a stopped container, also after a crash between create and copy.
  copy_scripts "$id"
  with_lock host "$FNKC_LOCK_TIMEOUT" -- admit_and_start
fi

ready
# Readiness is the commit point: from here on the replacement stays, whatever happens to its predecessor.
committed=true
[[ -z "$predecessor" ]] || replace_remove_predecessor "$FNKC_USER" "$project" "$predecessor"
journal_set running "$run" created "$created"
jq -cn --arg container "$name" --argjson created "$created" --arg image "$run" --arg revision "$revision" \
  --arg hostKey "$HOST_KEY" --arg pinned "$variant" --arg pin "$image" '
  {container: $container, sshPort: 22, created: $created, image: $image}
  + (if $pinned == "" then {} else {pinnedImage: $pin} end)
  + {revision: $revision, hostKey: $hostKey}'
