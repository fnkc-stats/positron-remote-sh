#!/usr/bin/env bash
# container.sh: creating a user's project container with every hardening flag, its volumes and network, and the
# scripts copied into it (docs/spec.md «Lifecycle»; ported from positron-remote src/agent.ts createArgs,
# ensureVolumes, startLocked, host, archOf and src/positron-server.ts checkPositron).
#
#   source "$FNKC_LIB/container.sh"     after config_require; sources capacity.sh, grammar.sh, provenance.sh
#
#   container_host                      HOST_ARCH (x64|arm64), HOST_CPUS, HOST_MEMORY (bytes) from docker info
#   image_arch <image-inspect-json>     x64 or arm64 of an image, or die
#   check_positron <image-inspect-json> <image> <version> <commit>
#                                       the image serves the client's Positron build (positron.commit label), or die
#   hostname_of <project>               the container's hostname
#   create_args <user> <project> <repository> <image> <arch> <ssh key> <extensions volume> <host cpus>
#                                       fill CREATE_ARGS: "create", the options, "--", the pinned image (last)
#   container_setup <image id>          the fnkcsh.setup label: sha256 of CREATE_ARGS, the copied files, the image ID
#   ensure_volumes <user> <project> <volume...>
#                                       create the missing ones with the project's labels; refuse a restored archive
#                                       and any volume under the name that is not the project's
#   ensure_network <user> <project>     create the project's network if missing; print its ID (owned, inspected)
#   create_container <setup> <revision> <image id> <network id>
#                                       docker create from CREATE_ARGS with the image and network IDs; print the ID
#   copy_scripts <container id>         container/ scripts into the stopped container, owned by root
#
# The caller holds the project lock (lock.sh). Every value that goes into an argument is checked against its
# gateway pattern here again (grammar.sh), so a caller's mistake cannot widen what a container gets. Objects are
# acted on by the ID of the inspect that passed the ownership check, never by a name that could have been
# replaced since.

# shellcheck shell=bash
[[ -n "${FNKC_CONTAINER_LOADED:-}" ]] && return 0
FNKC_CONTAINER_LOADED=1

# shellcheck source=server/lib/capacity.sh
source "${FNKC_LIB:?FNKC_LIB is not set}/capacity.sh"
# shellcheck source=server/lib/grammar.sh
source "$FNKC_LIB/grammar.sh"
# shellcheck source=server/lib/provenance.sh
source "$FNKC_LIB/provenance.sh"

# The container scripts (R9), next to server/ in the repository and in a release.
: "${FNKC_CONTAINER_DIR:=$FNKC_LIB/../../container}"

# Root in the container (the entrypoint, sshd) keeps only what they need: ownership of mount points and keys,
# sshd's privilege separation and port 22. No raw sockets, device nodes or file capabilities.
readonly -a CONTAINER_CAPABILITIES=(AUDIT_WRITE CHOWN DAC_OVERRIDE FOWNER KILL NET_BIND_SERVICE SETGID SETUID
  SYS_CHROOT)
# Inside the image (layout.ts), unchanged from positron-remote.
readonly CONTAINER_HOME=/home/analyst
readonly SERVER_DATA_DIR="$CONTAINER_HOME/.positron-server" LIBRARY_DIR="$CONTAINER_HOME/.fnkc-library"
readonly CONTAINER_BUSY_NOTICE_MINUTES=$((24 * 60))
# Copied before every start of a stopped container: file in FNKC_CONTAINER_DIR, path in the container, mode.
readonly -a CONTAINER_FILES=(
  'entrypoint.sh usr/local/bin/fnkc-entrypoint 755'
  'fnkc-projects.sh usr/local/bin/fnkc-projects 755'
  'idle-watch.sh usr/local/bin/fnkc-idle-watch 755'
  'Rprofile.R usr/local/lib/fnkc/Rprofile.R 644'
  'environment.R usr/local/lib/fnkc/environment.R 644'
  'snapshot.R usr/local/lib/fnkc/snapshot.R 644'
)
readonly FNKC_ID_RE='[0-9a-f]{64}'

CREATE_ARGS=()
# shellcheck disable=SC2034 # set by container_host for the caller
HOST_ARCH='' HOST_CPUS='' HOST_MEMORY=''

# _container_value <kind> <value>: the value passes its gateway pattern, or die with its message.
_container_value() {
  grammar_value "$1" "${2-}" || die "$GRAMMAR_ERROR"
  [[ "$GRAMMAR_VALUE" == "$2" ]] || die "invalid $1"
}

# shellcheck disable=SC2034 # HOST_* are read by the caller
container_host() {
  local info arch ncpu mem
  info="$(docker_ok -- info --format '{{.Architecture}} {{.NCPU}} {{.MemTotal}}')"
  read -r arch ncpu mem <<<"$info"
  case "$arch" in
    x86_64 | amd64) HOST_ARCH=x64 ;;
    aarch64 | arm64) HOST_ARCH=arm64 ;;
    *) refuse "unsupported host architecture: $(is_match '[A-Za-z0-9_.-]+' "$arch" 32 && printf '%s' "$arch")" ;;
  esac
  is_uint "$ncpu" && is_uint "$mem" && ((ncpu > 0 && mem > 0)) || die 'cannot determine host capacity'
  HOST_CPUS="$ncpu" HOST_MEMORY="$mem"
}

image_arch() {
  local arch
  arch="$(jq -r '.[0].Architecture // "" | strings' <<<"${1-}" 2>/dev/null)" || arch=''
  case "$arch" in
    amd64) printf 'x64\n' ;;
    arm64) printf 'arm64\n' ;;
    *) refuse "unsupported image architecture: $(is_match '[A-Za-z0-9_.-]+' "$arch" 32 && printf '%s' "$arch")" ;;
  esac
}

# The Positron build whose server the image contains (labels written by positron-remote's env/Dockerfile): an image
# serves exactly one build, and a client of another build is refused before a container is created, since Remote SSH
# would otherwise try to download a server.
check_positron() {
  local json="${1-}" image="${2-}" version="${3-}" commit="${4-}" built bv bc
  _container_value image "$image"
  _container_value version "$version"
  _container_value commit "$commit"
  built="$(jq -r '.[0].Config.Labels // {} | [(.["positron.version"] | strings) // "", (.["positron.commit"] | strings) // ""]
    | join(" ")' <<<"$json" 2>/dev/null)" || die "cannot inspect image: unexpected output from docker"
  read -r bv bc <<<"$built"
  if ! is_match "${FNKC_RE[version]}" "${bv-}" 64 || ! is_match "${FNKC_RE[commit]}" "${bc-}" 40; then
    refuse "$image has no Positron server (no positron.commit label): pin an image built with one"
  fi
  [[ "$bc" != "$commit" ]] || return 0
  local have="$bv" want="$version"
  if [[ "$bv" == "$version" ]]; then have="$bv (${bc:0:12})" want="$version (${commit:0:12})"; fi
  refuse "this project's image is built for Positron $have, but this computer has Positron $want." \
    "Install Positron $bv (and turn off its automatic updates), or pin an image built for $version in container.json"
}

hostname_of() {
  local h="${1-}"
  local LC_ALL=C
  h="${h//[^A-Za-z0-9-]/-}"
  while [[ "$h" == -* ]]; do h="${h#-}"; done
  while [[ "$h" == *- ]]; do h="${h%-}"; done
  h="${h:0:63}"
  printf '%s\n' "${h:-project}"
}

# _container_cpus <limit> <host cpus>: min(limit, host) as String(Number(x)) prints it: "1.50" → 1.5, "02" → 2.
_container_cpus() {
  local limit="$1" host="$2" int frac
  [[ "$limit" =~ ^([0-9]+)(\.([0-9]+))?$ ]] || die "invalid limits.cpus"
  int="${BASH_REMATCH[1]}" frac="${BASH_REMATCH[3]}"
  while [[ "$int" == 0?* ]]; do int="${int#0}"; done
  while [[ "$frac" == *0 ]]; do frac="${frac%0}"; done
  if ((${#int} > ${#host})) || { ((${#int} == ${#host})) && [[ "$int" > "$host" || ("$int" == "$host") ]]; }; then
    printf '%s\n' "$host"
  else
    printf '%s\n' "$int${frac:+.$frac}"
  fi
}

create_args() {
  local user="${1-}" project="${2-}" repository="${3-}" image="${4-}" arch="${5-}" key="${6-}" ext="${7-}"
  local host_cpus="${8-}" container cpus threads i platform=linux/arm64
  : "${CFG_JSON:?create_args: config_load first}"
  container="$(project_container "$user" "$project")"
  _container_value repository "$repository"
  _container_value image "$image"
  _container_value sshkey "$key"
  case "$arch" in
    x64) platform=linux/amd64 ;;
    arm64) ;;
    *) die "create_args: invalid architecture" ;;
  esac
  is_project_object_name volume "$user" "$project" "$ext" && [[ "$ext" == "$FNKC_PREFIX-ext-"* ]] ||
    die "create_args: not this project's extensions volume"
  is_uint "$host_cpus" && ((host_cpus > 0 && ${#host_cpus} <= 6)) || die "create_args: invalid host cpus"
  cpus="$(_container_cpus "$CFG_LIMIT_CPUS" "$host_cpus")"
  threads="${cpus%%.*}"
  ((threads >= 1)) || threads=1

  CREATE_ARGS=(
    create --name "$container" --hostname "$(hostname_of "$project")"
    --label "$LABEL_MANAGED=1" --label "$LABEL_USER=$user" --label "$LABEL_PROJECT=$project"
    --label "$LABEL_REPOSITORY=$repository" --restart no --platform "$platform")
  # Only where verification is required: the mark says that this image passed it under this policy (connect checks it).
  if [[ "$CFG_REQUIRE_PROVENANCE" == true ]]; then
    CREATE_ARGS+=(--label "$LABEL_PROVENANCE=$(provenance_container_mark "$image")")
  fi
  # No published port: connect reaches sshd through docker exec (sshd -i), never over the network (docs/spec.md
  # «connect»).
  CREATE_ARGS+=(--network "$(project_network "$user" "$project")")
  for i in "${!CFG_EXTRA_HOST_NAMES[@]}"; do
    CREATE_ARGS+=(--add-host "${CFG_EXTRA_HOST_NAMES[i]}:${CFG_EXTRA_HOST_IPS[i]}")
  done
  CREATE_ARGS+=(--log-driver json-file --log-opt max-size=10m --log-opt max-file=3
    -e "SSH_PUBLIC_KEY=$key" -e "FNKC_PROJECT=$project" -e "FNKC_IMAGE_DIGEST=$image"
    -e "FNKC_IDLE_MINUTES=$CFG_IDLE_MINUTES" -e "FNKC_CRAN_MIRROR=$CFG_CRAN_MIRROR"
    -e "OMP_NUM_THREADS=$threads" -e OPENBLAS_NUM_THREADS=1)
  if [[ -n "$CFG_IDLE_CHECK_SECONDS" ]]; then CREATE_ARGS+=(-e "FNKC_IDLE_INTERVAL=$CFG_IDLE_CHECK_SECONDS"); fi
  CREATE_ARGS+=(-e "FNKC_BUSY_NOTICE_MINUTES=$CONTAINER_BUSY_NOTICE_MINUTES"
    -e "FNKC_BUSY_STOP_MINUTES=$CONTAINER_BUSY_STOP_MINUTES"
    -v "$(project_volume "$user" "$project" project):$CONTAINER_HOME/$project"
    -v "$(project_volume "$user" "$project" data):$SERVER_DATA_DIR/data"
    -v "$(project_volume "$user" "$project" library):$LIBRARY_DIR"
    -v "$ext:$SERVER_DATA_DIR/extensions"
    --memory "$CFG_LIMIT_MEMORY" --memory-swap "$CFG_LIMIT_MEMORY" --cpus "$cpus" --pids-limit "$CFG_LIMIT_PIDS"
    # No core dumps: a crash while the container stops would write GBs into the project folder.
    --ulimit core=0
    --cap-drop ALL)
  for i in "${CONTAINER_CAPABILITIES[@]}"; do CREATE_ARGS+=(--cap-add "$i"); done
  # docker-init as PID 1 reaps orphans and passes docker stop to the entrypoint.
  CREATE_ARGS+=(--security-opt no-new-privileges --init --entrypoint /usr/local/bin/fnkc-entrypoint -- "$image")
}

# _container_file <entry>: sets _CF_SRC, _CF_DEST, _CF_MODE from one CONTAINER_FILES entry.
_container_file() {
  read -r _CF_SRC _CF_DEST _CF_MODE <<<"$1"
  _CF_SRC="$FNKC_CONTAINER_DIR/$_CF_SRC"
  [[ -f "$_CF_SRC" && -r "$_CF_SRC" ]] || die "container script missing: $_CF_SRC (reinstall fnkc-ctl)"
}

container_setup() {
  local image_id="${1-}" entry sum
  is_match "sha256:$FNKC_ID_RE" "$image_id" 71 || die "container_setup: invalid image id"
  ((${#CREATE_ARGS[@]} > 0)) || die "container_setup: create_args first"
  sum="$({
    printf '%s\0' "${CREATE_ARGS[@]}"
    printf '\0'
    for entry in "${CONTAINER_FILES[@]}"; do
      _container_file "$entry"
      printf '%s %s %s\0' "$_CF_DEST" "$_CF_MODE" "$(sha256sum <"$_CF_SRC")"
    done
    printf '\0%s' "$image_id"
  } | sha256sum)"
  sum="${sum%% *}"
  is_match "$FNKC_ID_RE" "$sum" 64 || die "container_setup: no checksum"
  printf '%s\n' "$sum"
}

# The message of positron-remote's restoredVolume.
_container_restored() {
  refuse "refusing volume $1: it holds a restored archive (label $LABEL_RESTORE), not the project's own data;" \
    "ask an administrator to inspect and remove it (docs/operations.md, restore)"
}

ensure_volumes() {
  local user="${1-}" project="${2-}" v json
  shift 2 || die "ensure_volumes: missing arguments"
  check_user "$user"
  check_project "$project"
  for v in "$@"; do
    is_project_object_name volume "$user" "$project" "$v" || die "ensure_volumes: $v is not a volume of this project"
    json="$(docker_inspect volume "$v")"
    if [[ -z "$json" ]]; then
      docker_ok -- volume create --label "$LABEL_MANAGED=1" --label "$LABEL_USER=$user" \
        --label "$LABEL_PROJECT=$project" -- "$v" >/dev/null
      json="$(docker_inspect volume "$v")"
      [[ -n "$json" ]] || die "volume $v was not created"
    fi
    if jq -e --arg r "$LABEL_RESTORE" '.[0].Labels // {} | has($r)' <<<"$json" >/dev/null; then
      _container_restored "$v"
    fi
    is_owned volume "$user" "$project" "$json" || refuse "refusing volume not owned by this user/project: $v"
  done
}

# Docker's words for used-up address pools: "all predefined address pools have been fully subnetted" (older), or
# "could not find an available, non-overlapping IPv4 address pool among the defaults to assign to the network".
readonly _CONTAINER_POOLS_FULL='address pools have been fully subnetted|available, non-overlapping IPv[46] address pool'

ensure_network() {
  local user="${1-}" project="${2-}" name json id
  name="$(project_network "$user" "$project")"
  json="$(own_object network "$user" "$project" "$name")"
  if [[ -z "$json" ]]; then
    docker_capture -- network create --label "$LABEL_MANAGED=1" --label "$LABEL_USER=$user" \
      --label "$LABEL_PROJECT=$project" -- "$name"
    if ((DOCKER_STATUS != 0)); then
      # Each project keeps its own bridge network while it exists (stopped too; start reuses the stopped container,
      # which refers to it), and positron-remote's projects draw on the same pools: Docker's default ones hold about
      # 30 networks (docs/admin-setup.md, default-address-pools). docker's stderr is only matched here, never shown:
      # _docker_why records it in the request's journal line.
      if [[ "$DOCKER_ERR" =~ $_CONTAINER_POOLS_FULL ]]; then
        _docker_why >/dev/null
        refuse --code capacity "host capacity reserved or exhausted: Docker has no free address range for the" \
          "project's network (its address pools are used up); ask the administrator to set default-address-pools"
      fi
      refuse "docker network create: $(_docker_why)"
    fi
    json="$(own_object network "$user" "$project" "$name")"
    [[ -n "$json" ]] || die "network $name was not created"
  fi
  id="$(jq -r '.[0].Id // "" | strings' <<<"$json")"
  is_match "$FNKC_ID_RE" "$id" 64 || die "cannot inspect network: unexpected output from docker"
  printf '%s\n' "$id"
}

create_container() {
  local setup="${1-}" revision="${2-}" image_id="${3-}" network_id="${4-}" n i id
  local -a args=("${CREATE_ARGS[@]}")
  is_match "$FNKC_ID_RE" "$setup" 64 || die "create_container: invalid setup"
  _container_value commit "$revision"
  is_match "sha256:$FNKC_ID_RE" "$image_id" 71 || die "create_container: invalid image id"
  is_match "$FNKC_ID_RE" "$network_id" 64 || die "create_container: invalid network id"
  n=${#args[@]}
  ((n > 3)) && [[ "${args[0]}" == create && "${args[n - 2]}" == -- ]] || die "create_container: create_args first"
  # The verified image ID and the inspected network ID, never names that could be moved or replaced meanwhile.
  args[n - 1]="$image_id"
  for ((i = 1; i < n - 2; i++)); do
    if [[ "${args[i]}" == --network ]]; then args[i + 1]="$network_id"; fi
  done
  id="$(docker_ok -- create --label "$LABEL_SETUP=$setup" --label "$LABEL_REVISION=$revision" "${args[@]:1}")"
  is_match "$FNKC_ID_RE" "$id" 64 || die "docker create: unexpected output"
  printf '%s\n' "$id"
}

_COPY_STAGE=''
_copy_scripts_cleanup() {
  [[ -z "$_COPY_STAGE" ]] || rm -rf -- "$_COPY_STAGE"
}

# In a subshell, so the staging directory goes on any exit, die included (on_exit there runs at the subshell's exit).
copy_scripts() (
  local id="${1-}" entry stage
  local -a names=()
  is_match "$FNKC_ID_RE" "$id" 64 || die "copy_scripts: invalid container id"
  _COPY_STAGE="$(mktemp -d)"
  stage="$_COPY_STAGE"
  on_exit _copy_scripts_cleanup
  for entry in "${CONTAINER_FILES[@]}"; do
    _container_file "$entry"
    mkdir -p -- "$stage/root/${_CF_DEST%/*}"
    cp -- "$_CF_SRC" "$stage/root/$_CF_DEST"
    chmod -- "$_CF_MODE" "$stage/root/$_CF_DEST"
    names+=("$_CF_DEST")
  done
  # Files only (Docker creates missing directories), owned by root, so the analyst can change none of them.
  tar -C "$stage/root" --format=ustar --owner=0 --group=0 --numeric-owner -cf "$stage/scripts.tar" -- "${names[@]}"
  docker_ok -- cp - "$id:/" <"$stage/scripts.tar" >/dev/null
)
