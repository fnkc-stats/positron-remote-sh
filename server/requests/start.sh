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
#   2. the image to run (the pinned image, or positronImage.image with its r-env.base label equal to the pin) is
#      resolved by images_environment (images.sh): missing → code image-missing with {image, arch}; the host's and
#      the image's architecture must agree and the image must serve the client's Positron build (check_positron);
#   3. the create arguments and their setup checksum (container.sh): an existing container whose setup or image ID
#      differs is "changed";
#   4. a running container is never replaced: unchanged, it is reconnected to as it is; changed, or without its
#      pinned image on the host, it is left to start_pending (update pending, R12);
#   5. a stopped changed container is left to start_replace (replacement and recovery container, R12);
#   6. otherwise: provenance before any create (requireProvenance; code provenance-refused), volumes, network,
#      docker create (new container), the container scripts copied into the stopped container, then under the host
#      lock the key recheck, admission (capacity.sh, codes quota and capacity) and docker start;
#   7. readiness: up to READY_CHECKS checks READY_POLL_SECONDS apart (the container runs, its host key can be read,
#      its sshd's pid is alive and `sshd -t` passes); a failure ends with the tail of the container's log.
# A container this request created and that did not become ready is removed again (never its volumes).
#
# StartResult: {container, sshPort: 22, created, image, revision, hostKey} and pinnedImage (the pin) when a
# positronImage runs. sshPort is 22: connect streams through `docker exec … sshd -i` and nothing is published
# (docs/spec.md «connect»).
#
# Not here yet: reading the existing checkout (its revision and pinned image, code checkout-pins; R51) and the
# extensions helper (R56). Until then the request's revision and image are used as they are.
# project-locks-v1: under the project lock; explicit-snapshot-v1: the container scripts (snapshot.R) copied on start.
# resumable-init-v1 comes with the checkout reader (R51).
# fnkc-capabilities: explicit-snapshot-v1 project-locks-v1
source "$FNKC_LIB/request.sh"
# shellcheck source=server/lib/config.sh
source "$FNKC_LIB/config.sh"
config_file=''
[[ ! -e "$FNKC_AGENT_CONFIG" ]] || config_file="$FNKC_AGENT_CONFIG"
config_require "$config_file"
# agent.json lockDir; read by lock.sh when it is sourced below (until R45 sets it for every request).
# shellcheck disable=SC2034
FNKC_LOCK_DIR="$CFG_LOCK_DIR"
# shellcheck source=server/lib/lock.sh
source "$FNKC_LIB/lock.sh"
# shellcheck source=server/lib/images.sh
source "$FNKC_LIB/images.sh"
# shellcheck source=server/lib/container.sh
source "$FNKC_LIB/container.sh"

# Readiness (agent.ts READY_CHECKS, readyPollMs, READY_LOG_LINES, READY_LOG_CHARS).
readonly READY_CHECKS=30 READY_POLL_SECONDS=0.2 READY_LOG_LINES=20 READY_LOG_CHARS=4000
# The label positron-remote's env/positron.Dockerfile gives a Positron variant: the environment image it is built on.
readonly IMAGE_LABEL_BASE=r-env.base
# The sshd health check inside the container: a fixed string, no input in it.
# shellcheck disable=SC2016 # expanded by the container's sh, not here
readonly READY_HEALTH='kill -0 "$(cat /run/fnkc-sshd.pid)" && /usr/sbin/sshd -t'
readonly ID_RE='[0-9a-f]{64}' IMAGE_ID_RE='sha256:[0-9a-f]{64}'

# --- helpers ----------------------------------------------------------------------------------------------------

# user_check <command...>: run a library check whose refusal (die) is meant for the user, and answer its message as
# the request's error. In a background job, so errexit stays on inside the check (an `||` would turn it off).
user_check() {
  local errf="$FNKC_REQ_DIR/start-check" rc=0 msg
  "$@" 2>"$errf" >/dev/null &
  wait "$!" || rc=$?
  ((rc != 0)) || return 0
  msg="$(tail -n 1 -- "$errf")"
  msg="${msg#"$FNKC_LOG_TAG: "}"
  fail "${msg:-start: check failed (status $rc)}"
}

# enrolled_key: the user's key as serve.sh reads it (first 16 KiB, trimmed), checked; empty when gone or invalid.
enrolled_key() {
  local file="$FNKC_KEYS_DIR/$FNKC_USER.pub" key
  [[ -f "$file" && -r "$file" ]] || return 0
  key="$(head -c 16385 -- "$file" 2>/dev/null)" || return 0
  key="${key#"${key%%[![:space:]]*}"}"
  key="${key%"${key##*[![:space:]]}"}"
  grammar_value sshkey "$key" || return 0
  printf '%s' "$key"
}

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

# ready: wait until the container serves SSH; sets HOST_KEY, else fails with the readiness log (agent.ts ready).
ready() {
  local i json running cur key_out checks='' why
  for ((i = 0; i < READY_CHECKS; i++)); do
    json="$(own_object container "$FNKC_USER" "$project" "$name")"
    running=false cur=''
    if [[ -n "$json" ]]; then
      running="$(jq -r '.[0].State.Running == true' <<<"$json")"
      cur="$(jq -r '.[0].Id // "" | strings' <<<"$json")"
    fi
    # Another container under the name (replaced meanwhile) counts as not running: it is never the one checked.
    if [[ "$running" != true || "$cur" != "$id" ]]; then
      fail "container failed to start: $name$(readiness_log "$checks")"
    fi
    docker_capture -- exec -- "$id" cat /etc/ssh/ssh_host_ed25519_key.pub
    local key_status=$DOCKER_STATUS
    key_out="$DOCKER_OUT" why="$DOCKER_ERR"
    docker_capture -- exec -- "$id" sh -c "$READY_HEALTH"
    if ((key_status == 0 && DOCKER_STATUS == 0)); then
      key_out="${key_out#"${key_out%%[![:space:]]*}"}"
      key_out="${key_out%"${key_out##*[![:space:]]}"}"
      check_value sshkey "$key_out"
      HOST_KEY="$key_out"
      return 0
    fi
    checks=''
    ((key_status == 0)) || checks="$why"
    if ((DOCKER_STATUS != 0)); then checks+="${checks:+$'\n'}$DOCKER_ERR"; fi
    sleep "$READY_POLL_SECONDS"
  done
  fail "container host key was not initialized: $name$(readiness_log "$checks")"
}

# admit_and_start: under the host lock. The key again (an offboarding may have run since the request began), then
# admission and docker start of the checked container ID.
admit_and_start() {
  [[ "$(enrolled_key)" == "$key" ]] || fail "no SSH key for user '$FNKC_USER' on this host"
  capacity_admit "$FNKC_USER" "$HOST_MEMORY"
  docker_ok -- start -- "$id" >/dev/null
}

# The update-pending reconnect and the replacement of a changed stopped container come with R12; until then both
# refuse, so a container is never replaced or removed here.
start_pending() {
  local why="$project is running with another setup or environment than this start would create;"
  fail "$why stop it after saving work and finishing jobs, then open it again"
}
start_replace() {
  local why="the container of $project was created with another setup (image, key, limits or fnkc-ctl version),"
  fail "$why and this host cannot replace it yet; ask the administrator"
}

# remove_created: on any exit before readiness, a container this request created goes again (never its volumes).
created=false committed=false id=''
remove_created() {
  local rc=$?
  if [[ "$created" == true && "$committed" != true && -n "$id" ]]; then
    docker_capture -- rm -f -- "$id"
    ((DOCKER_STATUS == 0)) || log warning "could not remove the container that did not become ready: $(_docker_why)"
  fi
  return "$rc"
}
trap remove_created EXIT

# --- the request ------------------------------------------------------------------------------------------------

[[ -n "${FNKC_STDIN_FILE:-}" && -f "$FNKC_STDIN_FILE" ]] || fail 'start: expected a JSON request on stdin'
fields_file="$FNKC_REQ_DIR/start-fields"
# One object; its fields as strings ("" for anything else), NUL bytes from \u0000 escapes replaced, each ending in a
# NUL byte: ok, project, repository, revision, image, positron version, positron commit, has positronImage, its
# image, client. Only checked values are used below; the raw ones go to the journal (startFields).
# shellcheck disable=SC2016 # a jq program, not shell
jq -j -s '
  def s: if type == "string" then gsub("\u0000"; "?") else "" end;
  if length == 1 and (.[0] | type) == "object" then
    .[0] | ["1", (.project | s), (.repository | s), (.revision | s), (.image | s),
      ((.positron | objects | .version) // null | s), ((.positron | objects | .commit) // null | s),
      (if has("positronImage") then "1" else "0" end), ((.positronImage | objects | .image) // null | s),
      (.client | s)]
  else ["0"] end
  | map(. + "\u0000") | add' <"$FNKC_STDIN_FILE" >"$fields_file" 2>/dev/null ||
  fail 'start: expected a JSON request on stdin'
mapfile -d '' -t f <"$fields_file"
[[ "${f[0]-}" == 1 && ${#f[@]} == 10 ]] || fail 'start: expected a JSON request on stdin'
journal_set project "${f[1]}" revision "${f[3]}" image "${f[4]}" positron "${f[5]}" client "${f[9]}"

check_value project "${f[1]}"
project="$GRAMMAR_VALUE"
check_value repository "${f[2]}"
repository="$GRAMMAR_VALUE"
[[ "$(repository_name "$repository")" == "$project" ]] || fail 'project name does not match repository'
check_value commit "${f[3]}"
revision="$GRAMMAR_VALUE"
user_check images_check "${f[4]}"
image="${f[4]}"
variant=''
if [[ "${f[7]}" == 1 ]]; then
  user_check images_check "${f[8]}"
  variant="${f[8]}"
fi
check_value version "${f[5]}"
version="$GRAMMAR_VALUE"
check_value commit "${f[6]}"
commit="$GRAMMAR_VALUE"
key="$(enrolled_key)"
[[ -n "$key" ]] || fail "no SSH key for user '$FNKC_USER' on this host"
run="${variant:-$image}"

name="$(project_container "$FNKC_USER" "$project")"
lock_acquire "$(project_lock "$FNKC_USER" "$project")"

c="$(own_object container "$FNKC_USER" "$project" "$name")"
running=false running_id=''
if [[ -n "$c" ]]; then
  label="$(jq -r --arg k "$LABEL_REPOSITORY" '.[0].Config.Labels // {} | .[$k] // "" | strings' <<<"$c")"
  [[ "$label" == "$repository" ]] || fail "project $project on this host is $label, not $repository"
  id="$(jq -r '.[0].Id // "" | strings' <<<"$c")"
  is_match "$ID_RE" "$id" 64 || die "cannot inspect container: unexpected ID from docker"
  running="$(jq -r '.[0].State.Running == true' <<<"$c")"
  if [[ "$running" == true ]]; then
    running_id="$(jq -r '.[0].Image // "" | strings' <<<"$c")"
    is_match "$IMAGE_ID_RE" "$running_id" 71 || die "cannot inspect container: unexpected image ID from docker"
  fi
fi

container_host
# Docker's immutable ID of the image to run, never a tag that could be moved (images.sh). With a variant the pinned
# environment itself is not needed on this host.
images_environment "$run" "$running_id"
if [[ -z "$ENV_ID" ]]; then
  # A running container is never replaced: without its image on this host at all, the update waits (not an upload).
  if [[ "$running" == true && "$IMAGE_STATE" == absent ]]; then start_pending; fi
  fail_image_missing "environment image $run ($HOST_ARCH) is not on this host yet" "$run" "$HOST_ARCH"
fi

docker_capture -- image inspect -- "$ENV_ID"
((DOCKER_STATUS == 0)) || die "cannot inspect image: $(_docker_why)"
img="$DOCKER_OUT"
jq -e 'type == "array" and length == 1 and (.[0] | type) == "object"' <<<"$img" >/dev/null 2>&1 ||
  die "cannot inspect image: unexpected output from docker"
user_check image_arch "$img"
arch="$(image_arch "$img")"
[[ "$arch" == "$HOST_ARCH" ]] || fail 'image architecture differs from host; use a native image or the remote server'
if [[ -n "$variant" ]]; then
  base="$(jq -r --arg k "$IMAGE_LABEL_BASE" '.[0].Config.Labels // {} | .[$k] // "" | strings' <<<"$img")"
  if [[ "$base" != "$image" ]]; then
    fail "$variant is not built on $image (its $IMAGE_LABEL_BASE label is '$base'): it would not run the project's environment"
  fi
fi
user_check check_positron "$img" "$run" "$version" "$commit"

ext="$(extensions_volume "$FNKC_USER" "$project" "$arch" "$commit")"
create_args "$FNKC_USER" "$project" "$repository" "$run" "$arch" "$key" "$ext" "$HOST_CPUS"
setup="$(container_setup "$ENV_ID")"
changed=false
if [[ -n "$c" ]]; then
  have="$(jq -r --arg k "$LABEL_SETUP" '[(.[0].Config.Labels // {} | .[$k] // "" | strings), (.[0].Image // "" | strings)]
    | join(" ")' <<<"$c")"
  [[ "$have" == "$setup $ENV_ID" ]] || changed=true
fi
if [[ "$changed" == true && "$running" == true ]]; then start_pending; fi
# Past this point a container is created or started from ENV_ID unless it runs unchanged: that needs an image this
# host trusts. The running container's unrecorded image is reconnected to only.
if [[ "$ENV_TRUSTED" != true && ("$running" != true || "$changed" == true) ]]; then
  fail_image_missing "environment image $run ($HOST_ARCH) is not on this host yet" "$run" "$HOST_ARCH"
fi
if [[ "$changed" == true ]]; then start_replace; fi

if [[ -z "$c" ]]; then
  # Provenance before any container is created from the image (an existing one was verified when it was created,
  # and connect checks its mark). images_provenance_verified refuses every image until R16.
  if [[ "$CFG_REQUIRE_PROVENANCE" == true ]]; then
    images_provenance_verified "$run"
    [[ "$IMAGE_PROVENANCE_OK" == true ]] ||
      fail_code provenance-refused "image provenance verification failed for $run: not verified on this host"
  fi
  ensure_volumes "$FNKC_USER" "$project" "$(project_volume "$FNKC_USER" "$project" project)" \
    "$(project_volume "$FNKC_USER" "$project" data)" "$(project_volume "$FNKC_USER" "$project" library)" "$ext"
  network_id="$(ensure_network "$FNKC_USER" "$project")"
  info "Creating the container of $project"
  id="$(create_container "$setup" "$revision" "$ENV_ID" "$network_id")"
  created=true
fi
if [[ "$running" != true ]]; then
  # On every start of a stopped container, also after a crash between create and copy.
  copy_scripts "$id"
  with_lock host "$FNKC_LOCK_TIMEOUT" -- admit_and_start
fi

HOST_KEY=''
ready
committed=true
journal_set running "$run" created "$created"
jq -cn --arg container "$name" --argjson created "$created" --arg image "$run" --arg revision "$revision" \
  --arg hostKey "$HOST_KEY" --arg pinned "$variant" --arg pin "$image" '
  {container: $container, sshPort: 22, created: $created, image: $image}
  + (if $pinned == "" then {} else {pinnedImage: $pin} end)
  + {revision: $revision, hostKey: $hostKey}'
