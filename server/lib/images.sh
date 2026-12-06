# shellcheck shell=bash disable=SC2034 # IMAGE_*, ENV_* and RECORD_* are read by the callers
# images.sh: environment images on this host, by digest pin and verified image ID (docs/spec.md «Images», «Names»;
# ported from positron-remote src/host-image.ts, src/image-store.ts imageOnHost, loadedRecord, recordExistingImage,
# src/validate.ts checkImage, src/oci.ts uploadedTag, src/agent.ts pinsOf, images, environment, imageId, untagStray,
# trustedEnvironmentImage).
#
#   source "$FNKC_LIB/config.sh"; config_require ...   first: the CFG_* settings are read from there
#   source "$FNKC_LIB/images.sh"                       sets FNKC_LOCK_DIR from lockDir unless it is set, sources
#                                                      docker.sh, lock.sh and provenance.sh
#
#   images_check <image>              checkImage: pinned form and repository in allowedImages, or die
#   images_repository <image>         the repository: the part before "@", minus a ":tag"
#   images_pin <image>                <repository>@sha256:<hex>, as project containers are pinned (pinOf)
#   images_uploaded_tag <image>       fnkcsh.local/<registry>/<path>:sha256-<hex>, the tag an upload is loaded under
#                                     (uploadedTag, in a name space only fnkc-ctl uses; see IMAGES_UPLOAD_NS)
#   images_loaded_record <image>      <imageStagingDir>/loaded/<hex>, this host's record of loading the upload
#   image_inspect <reference>         one image's inspect object, or nothing when Docker has no such image
#   image_on_host <image>             how the host holds the pinned image (imageOnHost); sets IMAGE_STATE, see below
#   images_resolve <image>            resolveHostImage: print the verified image ID, or die with why not
#   images_record_loaded <image> <id> write the loaded record (as IMAGES_RUN_AS, see below)
#   images_record_existing <image>    recordExistingImage; the caller holds the image-store lock; sets RECORD_STATE
#                                     (recorded|ready|refused), RECORD_ERROR, RECORD_CONTAINERS
#   images_pins_of                    stdin: one image inspect object; stdout: its pins in allowedImages, one a line
#   images_list_json <user>           the `images` request's HostImage[]
#   images_all_json                   every image on this Docker host, inspected, as one JSON array; dies when
#                                     Docker fails or lists an unexpected image ID
#   images_provenance_verified <image>   sets IMAGE_PROVENANCE_OK: the digest passed provenance verification here
#   images_trusted_environment        the image ID to read a user's volumes with when the project has no container
#                                     (trustedEnvironmentImage): the newest image with a pin in allowedImages that
#                                     image_on_host finds ready, never one picked by its name alone, and with
#                                     requireProvenance one whose digest passed verification here; nothing if none
#   images_environment <image> [running-id]
#                                     the start's image (environment): sets ENV_ID and ENV_TRUSTED, see below
#
# image_on_host sets (from imageOnHost):
#   IMAGE_STATE     ready | absent | unrecorded | invalid | moved
#   IMAGE_ID        ready: the immutable image ID to run (pulled: Docker's image for repository@digest; uploaded:
#                   the ID recorded when the checked upload was loaded); unrecorded/invalid/moved: what the tag names
#   IMAGE_TAG       the upload tag, IMAGE_RECORDED (moved) the recorded ID, IMAGE_STRAY_ID (ready) the image the
#                   upload tag names when it is not the pulled one (normal on the containerd image store, where a pull
#                   and a load of the same content get different IDs; on the classic store, a moved tag)
# A pulled image wins over the tag (Docker resolved the digest itself); nothing ever runs by the tag, which can be
# moved to any image. A pulled image without that digest, or an image ID that is not sha256:<64 hex>, dies.
#
# Functions that report a refusal through variables return 0: a caller's `||` or `if` would turn errexit off inside
# them (CLAUDE.md «Bash rules»). Call image_on_host and images_record_existing as plain commands, never in "$(...)"
# (their variables would be lost) and never as a condition.
#
# images_environment (agent.ts environment, imageId) sets:
#   ENV_ID          the immutable image ID to run, or empty when the host has no usable image: the start then answers
#                   image-missing and the client sends the image
#   ENV_TRUSTED     true for a ready image (image_on_host); false only for an upload tag without a record that names
#                   exactly <running-id>, the image ID of the project's running container: it serves only to reconnect
#                   to that container as it is and to read its checkout, never to create, replace or start one
# A missing image is pulled (docker pull <repository>@<digest>) only with pullImages, under the image-store lock, and
# checked again under that lock first (another start may have pulled or an upload loaded it meanwhile); a failed pull
# is a warning and leaves ENV_ID empty. A moved tag, a damaged record, or an unrecorded tag naming another image is
# never used (a warning). When the upload tag names another image than the pulled one in use (IMAGE_STRAY_ID), the tag
# is removed with a warning; while a container still uses that image Docker refuses, which is only noted (info), so
# it does not warn on every start; any other failure to remove it warns. IMAGE_STATE and the other IMAGE_* variables
# are those of the last check, so a caller can tell an absent image (IMAGE_STATE=absent) from an untrusted tag.
# Like image_on_host, call it as a plain command; it returns 0 and dies only on what image_on_host dies on, an invalid
# <running-id>, or a busy image-store lock.
#
# IMAGES_RUN_AS: a command prefix (array) the record is written with; admin commands running as root set it to the
# gateway account (setpriv), so a link placed in that account's folder is never followed as root. Empty: as this
# process.

[[ -n "${FNKC_IMAGES_LOADED:-}" ]] && return 0
FNKC_IMAGES_LOADED=1

[[ -n "${CFG_JSON:-}" ]] || {
  printf 'images.sh: load the settings first (config_require)\n' >&2
  exit 1
}
: "${FNKC_LOCK_DIR:=$CFG_LOCK_DIR}"
# shellcheck source=server/lib/docker.sh
source "$FNKC_LIB/docker.sh"
# shellcheck source=server/lib/lock.sh
source "$FNKC_LIB/lock.sh"
# shellcheck source=server/lib/provenance.sh
source "$FNKC_LIB/provenance.sh"

readonly IMAGES_ID_RE='sha256:[0-9a-f]{64}'
# A reference image_inspect accepts: a pin (repository@sha256:<hex>, the image argument pattern) or an upload tag.
readonly IMAGES_REF_RE='[a-z0-9][a-z0-9._/:-]*(@sha256:[0-9a-f]{64}|:sha256-[0-9a-f]{64})'
# Docker inspects at most this many objects per call (docker.ts images).
readonly IMAGES_INSPECT_CHUNK=200
# Uploads are loaded under fnkcsh.local/<registry>/<path>:sha256-<hex>, never under positron-remote's shared
# <repository>:sha256-<hex>: on the containerd image store a load writes its own manifest, so two tools loading one
# upload get different image IDs, and a shared tag would look moved to each (docs/plan.md decision 9). ".local" is the
# mDNS name space (RFC 6762), never a public registry, and nothing is ever pushed to or pulled from this name. Layers
# stay shared, so the own tag costs no space.
readonly IMAGES_UPLOAD_NS=fnkcsh.local

declare -a IMAGES_RUN_AS=()
IMAGE_STATE='' IMAGE_ID='' IMAGE_TAG='' IMAGE_RECORDED='' IMAGE_STRAY_ID=''
IMAGE_PROVENANCE_OK=false
ENV_ID='' ENV_TRUSTED=false
RECORD_STATE='' RECORD_ERROR='' RECORD_CONTAINERS=''

# pinsOf on one inspect object: the digests it was pulled by and our upload tags it carries, both only in the
# allowed repositories, as repository@sha256:<hex>, sorted and unique. $allowed: _images_allowed_json, {repos: the
# allowedImages array, tags: {<upload tag repository>: <allowed repository>}}. positron-remote's shared upload tags
# (<repository>:sha256-<hex>) are no pins here: this host neither trusts, lists nor removes them.
# shellcheck disable=SC2016 # a jq program, not shell
readonly IMAGES_PINS_JQ='
  def pins($allowed):
    ([(.RepoDigests // [])[] | strings
      | capture("\\A(?<r>[^@]+)@(?<d>sha256:[0-9a-f]{64})\\z") | select(.r as $r | any($allowed.repos[]; . == $r))
      | "\(.r)@\(.d)"]
     + [(.RepoTags // [])[] | strings
      | capture("\\A(?<t>.+):sha256-(?<h>[0-9a-f]{64})\\z") | select(.t as $t | $allowed.tags | has($t))
      | "\($allowed.tags[.t])@sha256:\(.h)"])
    | unique;'

# isProjectContainer and containerPin (image-store.ts) on one container inspect object. Label values are checked
# against the user and project patterns before the name is compared, so no name is built from an unchecked value.
# The callers pass names.sh's patterns as $ure and $pre (jq --arg), so they are written only there.
# shellcheck disable=SC2016 # a jq program, not shell
readonly IMAGES_CONTAINER_JQ='
  def labels: (.Config.Labels | objects) // {};
  def is_project_container($prefix; $lu; $lp):
    labels as $l | ($l[$lu] | strings) as $u | ($l[$lp] | strings) as $p
    | ($u | test("\\A(" + $ure + ")\\z")) and ($p | test("\\A(" + $pre + ")\\z"))
      and ((.Name | strings | ltrimstr("/")) == "\($prefix)-\($u)-\($p)");
  def container_pin:
    first((.Config.Env // [])[] | strings | select(startswith("FNKC_IMAGE_DIGEST=")) | ltrimstr("FNKC_IMAGE_DIGEST="))
    // "" | capture("\\A(?<n>[a-z0-9][a-z0-9._/:-]*)@(?<d>sha256:[0-9a-f]{64})\\z")
    | "\(.n | sub(":[^/:]+\\z"; ""))@\(.d)";'

images_check() {
  local image="${1-}" repository a list=''
  [[ -n "$image" ]] || refuse "no environment image given"
  is_match '[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}' "$image" 1024 ||
    refuse "image must be pinned as repository@sha256:<64 lowercase hex digits>: ${image:0:200}"
  repository="$(images_repository "$image")"
  for a in "${CFG_ALLOWED_IMAGES[@]}"; do
    [[ "$repository" != "$a" ]] || return 0
    list+="${list:+, }$a"
  done
  refuse "image not allowed on this host: $image (allowed: $list)"
}

images_repository() {
  local name="${1%%@*}"
  # A ":tag" is a ":" with no "/" after it; a registry port is followed by a "/".
  if [[ "$name" =~ ^(.*):[^/:]+$ ]]; then name="${BASH_REMATCH[1]}"; fi
  printf '%s\n' "$name"
}

images_pin() {
  printf '%s@%s\n' "$(images_repository "$1")" "${1##*@}"
}

# _images_upload_repo <repository>: the repository part of its upload tag, fnkcsh.local/<registry>/<path>. The first
# component is the registry when Docker reads it as one (a "/" follows it and it has a "." or ":" or is localhost),
# else docker.io. A registry port's ":" becomes "_", which no allowed repository has (images_check), so two
# repositories never share an upload tag.
_images_upload_repo() {
  local repository="$1" first
  first="${repository%%/*}"
  if [[ "$repository" == */* && ("$first" == *[.:]* || "$first" == localhost) ]]; then
    printf '%s/%s%s\n' "$IMAGES_UPLOAD_NS" "${first//:/_}" "${repository#"$first"}"
  else
    printf '%s/docker.io/%s\n' "$IMAGES_UPLOAD_NS" "$repository"
  fi
}

images_uploaded_tag() {
  local digest="${1##*@}"
  printf '%s:sha256-%s\n' "$(_images_upload_repo "$(images_repository "$1")")" "${digest#sha256:}"
}

images_loaded_record() {
  local digest="${1##*@}"
  is_match '[0-9a-f]{64}' "${digest#sha256:}" 64 || die "images_loaded_record: not a pinned image"
  printf '%s/loaded/%s\n' "$CFG_IMAGE_STAGING_DIR" "${digest#sha256:}"
}

image_inspect() {
  local ref="${1-}"
  is_match "$IMAGES_REF_RE" "$ref" 1100 || die "image_inspect: invalid image reference"
  docker_capture -- image inspect -- "$ref"
  if ((DOCKER_STATUS != 0)); then
    _docker_only_missing && return 0
    refuse "cannot inspect image: $(_docker_why)"
  fi
  jq -ce 'if type == "array" and length == 1 and (.[0] | type) == "object" then .[0] else error("") end' \
    <<<"$DOCKER_OUT" 2>/dev/null || die "cannot inspect image: unexpected output from docker"
}

# _images_id <inspect object> <what>: its .Id, which must be sha256:<64 hex>.
_images_id() {
  local id
  id="$(jq -r '.Id | strings' <<<"$1")"
  is_match "$IMAGES_ID_RE" "$id" 71 || die "unexpected image ID for $2: ${id:0:80}"
  printf '%s\n' "$id"
}

# _images_record_of <image>: none, invalid, or the recorded image ID (loadedRecordOf). A record that cannot be read
# or names no image ID is invalid, never taken for a missing one.
_images_record_of() {
  local file text
  file="$(images_loaded_record "$1")"
  if [[ ! -e "$file" ]]; then
    printf 'none\n'
    return 0
  fi
  # Only a regular file is read: a FIFO or device under the name would block or never end.
  if [[ ! -f "$file" ]] || ! text="$(head -c 256 -- "$file" 2>/dev/null)"; then
    printf 'invalid\n'
    return 0
  fi
  text="${text#"${text%%[![:space:]]*}"}"
  text="${text%"${text##*[![:space:]]}"}"
  if is_match "$IMAGES_ID_RE" "$text" 71; then printf '%s\n' "$text"; else printf 'invalid\n'; fi
}

image_on_host() {
  local image="${1-}" pinned pulled uploaded record tag_id
  IMAGE_STATE='' IMAGE_ID='' IMAGE_TAG='' IMAGE_RECORDED='' IMAGE_STRAY_ID=''
  images_check "$image"
  pinned="$(images_pin "$image")"
  IMAGE_TAG="$(images_uploaded_tag "$image")"
  pulled="$(image_inspect "$pinned")"
  if [[ -n "$pulled" ]] &&
    [[ "$(jq -r --arg p "$pinned" 'any((.RepoDigests // [])[]; . == $p)' <<<"$pulled")" != true ]]; then
    refuse "Docker's image for $pinned does not carry that digest; refusing it"
  fi
  uploaded="$(image_inspect "$IMAGE_TAG")"
  tag_id=''
  [[ -z "$uploaded" ]] || tag_id="$(_images_id "$uploaded" "$IMAGE_TAG")"
  if [[ -n "$pulled" ]]; then
    IMAGE_ID="$(_images_id "$pulled" "$pinned")"
    IMAGE_STATE=ready
    [[ -z "$tag_id" || "$tag_id" == "$IMAGE_ID" ]] || IMAGE_STRAY_ID="$tag_id"
    return 0
  fi
  if [[ -z "$uploaded" ]]; then
    IMAGE_STATE=absent
    return 0
  fi
  IMAGE_ID="$tag_id"
  record="$(_images_record_of "$image")"
  case "$record" in
    none) IMAGE_STATE=unrecorded ;;
    invalid) IMAGE_STATE=invalid ;;
    "$tag_id") IMAGE_STATE=ready ;;
    *)
      IMAGE_STATE=moved
      IMAGE_RECORDED="$record"
      ;;
  esac
}

# Sets IMAGE_PROVENANCE_OK=true when <image>'s digest passed provenance verification on this host under the current
# policy (provenance.sh provenance_verified: its verifiedDir mark), else false; returns 0.
images_provenance_verified() {
  provenance_verified "${1-}"
  IMAGE_PROVENANCE_OK="$PROVENANCE_OK"
}

# A private directory can hide a record from the existence check. Check the nearest visible
# parent for search permission, including when the staging or loaded directory appears absent.
_images_upload_record_inaccessible() {
  local record="$1" dir
  if [[ -e "$record" ]]; then
    [[ ! -r "$record" ]]
    return
  fi
  dir="${record%/*}"
  while [[ -n "$dir" && ! -e "$dir" ]]; do
    dir="${dir%/*}"
  done
  [[ -d "$dir" && ! -x "$dir" ]]
}

images_resolve() {
  local image="${1-}" pinned record
  images_check "$image"
  if [[ "$CFG_REQUIRE_PROVENANCE" == true ]]; then
    images_provenance_verified "$image"
    [[ "$IMAGE_PROVENANCE_OK" == true ]] ||
      die "$image has not passed provenance verification on this host; use an image a project here was opened with"
  fi
  image_on_host "$image"
  if ((EUID != 0)) && [[ "$IMAGE_STATE" == unrecorded || "$IMAGE_STATE" == invalid ]]; then
    record="$(images_loaded_record "$image")"
    if _images_upload_record_inaccessible "$record"; then
      die "reading the upload record requires root. Run sudo /opt/fnkc-ctl-sh/fnkc-ctl admin resolve-image $image"
    fi
  fi
  case "$IMAGE_STATE" in
    ready) printf '%s\n' "$IMAGE_ID" ;;
    absent) die "image not on this host: $image (open a project that pins it first)" ;;
    unrecorded)
      pinned="$(images_pin "$image")"
      die "no record of the upload of $image on this host (loaded by an older fnkc-ctl or by hand): its tag $IMAGE_TAG" \
        "cannot be trusted. Pull it by digest (docker pull $pinned), record it while a project container uses it" \
        "(sudo /opt/fnkc-ctl-sh/fnkc-ctl admin record-image $image), or use an image uploaded since the update"
      ;;
    invalid)
      record="$(images_loaded_record "$image")"
      die "the record of the upload of $image on this host ($record) names no image ID: its tag $IMAGE_TAG cannot be" \
        "trusted. Remove the tag (docker image rm $IMAGE_TAG) and open a project with the image to upload it again"
      ;;
    moved) die "$IMAGE_TAG now names $IMAGE_ID, not the image $IMAGE_RECORDED that was uploaded for $image; refusing it" ;;
    *) die "images_resolve: unexpected state" ;;
  esac
}

images_record_loaded() {
  local image="${1-}" id="${2-}" file dir tmp
  is_match "$IMAGES_ID_RE" "$id" 71 || die "images_record_loaded: invalid image ID"
  file="$(images_loaded_record "$image")"
  dir="${file%/*}" tmp="$file.tmp"
  (
    umask 077
    "${IMAGES_RUN_AS[@]}" mkdir -p -m 700 -- "$dir" &&
      "${IMAGES_RUN_AS[@]}" rm -f -- "$tmp" &&
      "${IMAGES_RUN_AS[@]}" dd "of=$tmp" status=none <<<"$id" &&
      "${IMAGES_RUN_AS[@]}" mv -fT -- "$tmp" "$file"
  ) || die "could not record the loaded image ID of $image in $file"
}

# _images_inspect_all <container|image> <id...>: one JSON array of the objects, listed a moment ago; those gone
# meanwhile are skipped (docker.ts inspectAll). Fed to jq on stdin, never as an argument (whose size is capped).
_images_inspect_all() {
  local kind="$1" all='' i
  shift
  local -a ids=("$@")
  for ((i = 0; i < ${#ids[@]}; i += IMAGES_INSPECT_CHUNK)); do
    docker_capture -- "$kind" inspect -- "${ids[@]:i:IMAGES_INSPECT_CHUNK}"
    if ((DOCKER_STATUS != 0)) && ! _docker_only_missing; then refuse "cannot inspect ${kind}s: $(_docker_why)"; fi
    all+="${DOCKER_OUT:-[]}"$'\n'
  done
  jq -cs 'if all(.[]; type == "array") then add // [] else error("") end' <<<"$all" 2>/dev/null ||
    die "cannot inspect ${kind}s: unexpected output from docker"
}

# _images_ids <pattern> <listing>: the listing's words, each checked, without repeats, one per line.
_images_ids() {
  local re="$1" w
  local -A seen=()
  local -a words=()
  read -r -d '' -a words <<<"$2" || true
  for w in "${words[@]}"; do
    is_match "$re" "$w" 71 || die "docker: unexpected id in listing"
    [[ -n "${seen[$w]+x}" ]] || printf '%s\n' "$w"
    seen[$w]=1
  done
}

# images_all_json: every image on this Docker host, inspected (public, see the header); _images_managed_containers:
# every container with fnkcsh.managed=1, inspected. Both as one JSON array.
# Each step is its own assignment: a failure inside "$(...)" used as an argument, or in "< <(...)", would be lost.
images_all_json() {
  local listing ids
  local -a list=()
  listing="$(docker_ok -- image ls -q --no-trunc)"
  ids="$(_images_ids "$IMAGES_ID_RE" "$listing")"
  [[ -z "$ids" ]] || mapfile -t list <<<"$ids"
  _images_inspect_all image "${list[@]}"
}

_images_managed_containers() {
  local listing ids
  local -a list=()
  listing="$(docker_ok -- ps -aq --no-trunc --filter "label=$LABEL_MANAGED=1")"
  ids="$(_images_ids '[0-9a-f]{64}' "$listing")"
  [[ -z "$ids" ]] || mapfile -t list <<<"$ids"
  _images_inspect_all container "${list[@]}"
}

# _images_allowed_json: {repos: allowedImages, tags: {<upload tag repository>: <allowed repository>}}; when two
# spellings of one Docker repository (r-env, docker.io/r-env) share an upload tag repository, the first listed wins.
_images_allowed_json() {
  local a
  local -a pairs=()
  for a in "${CFG_ALLOWED_IMAGES[@]}"; do pairs+=("$a" "$(_images_upload_repo "$a")"); done
  jq -cn '$ARGS.positional as $p | {repos: [$p[range(0; $p | length; 2)]],
    tags: ([range(0; $p | length; 2) as $i | {key: $p[$i + 1], value: $p[$i]}] | reverse | from_entries)}' \
    --args "${pairs[@]}" # allowedImages entries start with [a-z0-9] (config.sh), never read as options
}

images_pins_of() {
  local allowed
  allowed="$(_images_allowed_json)"
  jq -r --argjson allowed "$allowed" "$IMAGES_PINS_JQ"' pins($allowed)[]'
}

images_list_json() {
  local user="${1-}" imgs cs allowed
  check_user "$user"
  imgs="$(images_all_json)"
  cs="$(_images_managed_containers)"
  allowed="$(_images_allowed_json)"
  # Other users' containers are only counted: their names stay private.
  printf '%s\n%s\n' "$imgs" "$cs" | jq -cs --argjson allowed "$allowed" --arg user "$user" \
    --arg prefix "$FNKC_PREFIX" --arg lu "$LABEL_USER" --arg lp "$LABEL_PROJECT" \
    --arg ure "$FNKC_USER_RE" --arg pre "$FNKC_PROJECT_RE" "$IMAGES_PINS_JQ $IMAGES_CONTAINER_JQ"'
    .[1] as $cs
    | [.[0][] | objects | (.Id | strings) as $id | pins($allowed) as $refs | select($refs | length > 0)
      | [$cs[] | objects | select(.Image == $id)] as $users
      | {references: $refs, id: $id, architecture: (.Architecture // ""), size: ((.Size | numbers) // 0)}
        + (if (.Created | type) == "string" then {created: .Created} else {} end)
        + {labels: ((.Config.Labels | objects) // {} | with_entries(select((.key | test("\\A(r-env|positron)\\."))
            and (.value | type) == "string"))),
          containers: ($users | length),
          running: ([$users[] | select(.State.Running == true)] | length),
          projects: ([$users[] | select(is_project_container($prefix; $lu; $lp)) | labels
            | select(.[$lu] == $user) | .[$lp]] | sort)}]
    | to_entries | sort_by([(.value.created // ""), -.key]) | reverse | map(.value)'
}

images_record_existing() {
  local image="${1-}" pin found
  RECORD_STATE='' RECORD_ERROR='' RECORD_CONTAINERS=''
  is_lock_held image-store || die "images_record_existing: hold the image-store lock"
  image_on_host "$image"
  case "$IMAGE_STATE" in
    ready)
      RECORD_STATE=ready
      return 0
      ;;
    absent) RECORD_ERROR="$image is not on this host: there is nothing to record" ;;
    invalid)
      RECORD_ERROR="the record of the upload of $image ($(images_loaded_record "$image")) names no image ID; it is not"
      RECORD_ERROR+=" overwritten: remove the tag (docker image rm $IMAGE_TAG) and open a project with the image to"
      RECORD_ERROR+=" upload it again"
      ;;
    moved)
      RECORD_ERROR="$IMAGE_TAG now names $IMAGE_ID, not the image $IMAGE_RECORDED that was uploaded for $image;"
      RECORD_ERROR+=" nothing recorded"
      ;;
    unrecorded) ;;
    *) die "images_record_existing: unexpected state" ;;
  esac
  if [[ -n "$RECORD_ERROR" ]]; then
    RECORD_STATE=refused
    return 0
  fi
  pin="$(images_pin "$image")"
  # The evidence (recordExistingImage): project containers fnkc-ctl created pinned to this digest, all running the
  # image the tag names now, at least one of them created from the tag or that image ID.
  found="$(_images_managed_containers | jq -c --arg pin "$pin" --arg id "$IMAGE_ID" --arg tag "$IMAGE_TAG" \
    --arg prefix "$FNKC_PREFIX" --arg lu "$LABEL_USER" --arg lp "$LABEL_PROJECT" --arg lm "$LABEL_MANAGED" \
    --arg ure "$FNKC_USER_RE" --arg pre "$FNKC_PROJECT_RE" "$IMAGES_CONTAINER_JQ"'
    [.[] | objects | select(labels[$lm] == "1" and is_project_container($prefix; $lu; $lp) and container_pin == $pin)
      | {name: (.Name | ltrimstr("/")), image: (.Image // ""), from: (.Config.Image // "")}] as $pinned
    | {pinned: ($pinned | map(.name)),
       other: (first($pinned[] | select(.image != $id)) // null),
       proof: ([$pinned[] | select(.from == $tag or .from == $id) | .name] | sort)}')"
  if [[ "$(jq '.pinned | length' <<<"$found")" == 0 ]]; then
    RECORD_ERROR="no project container on this host pins $pin, so nothing shows that $IMAGE_TAG names the checked"
    RECORD_ERROR+=" upload; pull it by digest (docker pull $pin) or remove the tag and open a project with the image"
    RECORD_ERROR+=" to upload it again"
  elif [[ "$(jq '.other != null' <<<"$found")" == true ]]; then
    RECORD_ERROR="$(jq -r '.other | "\(.name) runs \(.image)"' <<<"$found"), not $IMAGE_ID that $IMAGE_TAG names: the"
    RECORD_ERROR+=" tag has named another image since that container was created; nothing recorded. Remove the tag"
    RECORD_ERROR+=" and open a project with the image to upload it again"
  elif [[ "$(jq '.proof | length' <<<"$found")" == 0 ]]; then
    RECORD_ERROR="$(jq -r '.pinned | join(", ")' <<<"$found") was not created from $IMAGE_TAG or $IMAGE_ID;"
    RECORD_ERROR+=" nothing recorded"
  fi
  if [[ -n "$RECORD_ERROR" ]]; then
    RECORD_STATE=refused
    return 0
  fi
  images_record_loaded "$image" "$IMAGE_ID"
  RECORD_STATE=recorded
  RECORD_CONTAINERS="$(jq -r '.proof | join(", ")' <<<"$found")"
}

# A pull may take long on a slow registry; the image-store lock is waited for as long as a pull and a load take
# (agent.ts environment: 20 and 35 minutes).
readonly IMAGES_PULL_TIMEOUT=1200 IMAGES_STORE_LOCK_TIMEOUT=2100

# Keep the environment warning in the start request's journal as well as the existing log.
_images_environment_warn() {
  log warning "$*"
  if [[ -n "${FNKC_REQ_DIR-}" ]] && declare -F journal_warn >/dev/null; then
    journal_warn "$*" || true
  fi
}

# _images_untag_stray <image>: untagStray for IMAGE_TAG naming IMAGE_STRAY_ID, not the pulled image in use.
_images_untag_stray() {
  local image="$1" tag="$IMAGE_TAG" stray="$IMAGE_STRAY_ID" what why nl=$'\n'
  what="$tag names $stray, not the image Docker pulled for $image, which is used"
  docker_capture -- image rm --no-prune -- "$tag"
  if ((DOCKER_STATUS == 0)); then
    _images_environment_warn "$what; the stray tag was removed"
    return 0
  fi
  why="$(_docker_why)"
  docker_capture -- ps -aq --no-trunc --filter "ancestor=$stray"
  if ((DOCKER_STATUS == 0)) && [[ -n "${DOCKER_OUT//[[:space:]]/}" ]]; then
    log info "$what; the stray tag stays while a container uses that image, and is removed on a later start"
    return 0
  fi
  _images_environment_warn "$what; could not remove the stray tag (${why##*"$nl"})"
}

# _images_env_id <image> <warn|quiet> [running-id]: imageId; sets ENV_ID and ENV_TRUSTED (ENV_ID empty: none usable).
_images_env_id() {
  local image="$1" warn="$2" running="${3-}" why
  ENV_ID='' ENV_TRUSTED=false
  image_on_host "$image"
  if [[ "$IMAGE_STATE" == ready ]]; then
    # In an if body, not after ||, so errexit stays on inside.
    if [[ -n "$IMAGE_STRAY_ID" ]]; then _images_untag_stray "$image"; fi
    ENV_ID="$IMAGE_ID" ENV_TRUSTED=true
    return 0
  fi
  if [[ "$IMAGE_STATE" == unrecorded && -n "$running" && "$IMAGE_ID" == "$running" ]]; then
    if [[ "$warn" == warn ]]; then
      _images_environment_warn "$IMAGE_TAG on this host has no record of its upload; the running project keeps it until it stops," \
        "then the image will be sent from your computer again"
    fi
    ENV_ID="$IMAGE_ID"
    return 0
  fi
  [[ "$warn" == warn && "$IMAGE_STATE" != absent ]] || return 0
  case "$IMAGE_STATE" in
    moved) why='names another image than was uploaded' ;;
    invalid) why='has a damaged record of its upload' ;;
    *) why='has no record of its upload' ;;
  esac
  _images_environment_warn "$IMAGE_TAG on this host $why; it is not used, and the image will be sent from your computer again"
}

# _images_env_pull <image>: under the image-store lock, check again, then pull by digest and check once more.
_images_env_pull() {
  local image="$1" pin why nl=$'\n'
  is_lock_held image-store || die "_images_env_pull: hold the image-store lock"
  _images_env_id "$image" quiet
  [[ -z "$ENV_ID" ]] || return 0
  pin="$(images_pin "$image")"
  log info "Pulling immutable environment $pin"
  docker_capture -t "$IMAGES_PULL_TIMEOUT" -- pull -q -- "$pin"
  if ((DOCKER_STATUS == 0)); then
    _images_env_id "$image" quiet
    [[ -z "$ENV_ID" ]] || return 0
    why='Docker does not show it by its digest'
  else
    why="$(_docker_why)"
    why="${why##*"$nl"}"
  fi
  _images_environment_warn "could not pull $pin ($why); it will be sent from your computer"
}

images_environment() {
  local image="${1-}" running="${2-}"
  ENV_ID='' ENV_TRUSTED=false
  images_check "$image"
  if [[ -n "$running" ]]; then
    is_match "$IMAGES_ID_RE" "$running" 71 || die "images_environment: invalid running image ID"
  fi
  _images_env_id "$image" warn "$running"
  [[ -z "$ENV_ID" && "$CFG_PULL_IMAGES" == true ]] || return 0
  with_lock image-store "$IMAGES_STORE_LOCK_TIMEOUT" -- _images_env_pull "$image"
}

images_trusted_environment() {
  local imgs allowed pins pin out rc
  local -a list=()
  imgs="$(images_all_json)"
  allowed="$(_images_allowed_json)"
  # Newest first; equal times keep Docker's order (the source's stable sort).
  pins="$(jq -r --argjson allowed "$allowed" "$IMAGES_PINS_JQ"'
    [.[] | objects | {c: (.Created // "" | strings), p: pins($allowed)} | select(.p | length > 0)]
    | reverse | sort_by(.c) | reverse | .[].p[]' <<<"$imgs")"
  [[ -z "$pins" ]] || mapfile -t list <<<"$pins"
  for pin in "${list[@]}"; do
    # imageOnHost(...).catch(() => undefined): a pin that cannot be checked is skipped. In a plain subshell with
    # errexit on inside: as an `||` or `if` condition, errexit would be off in there.
    set +e
    # Under requireProvenance only a pin verified here under the current policy (provenance_accepted).
    out="$(
      set -e
      FNKC_REFUSE_DIES=1
      provenance_accepted "$pin"
      [[ "$PROVENANCE_OK" == true ]] || exit 0
      image_on_host "$pin" >/dev/null
      printf '%s %s' "$IMAGE_STATE" "$IMAGE_ID"
    )"
    rc=$?
    set -e
    if ((rc == 0)) && [[ "$out" =~ ^ready\ (sha256:[0-9a-f]{64})$ ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"
      return 0
    fi
  done
}
