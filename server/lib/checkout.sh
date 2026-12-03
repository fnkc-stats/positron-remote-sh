# shellcheck shell=bash
# checkout.sh: the durable checkout in a project's volume, read for the checkout query and for the start
# (docs/spec.md «Lifecycle»; reference/lifecycle.md «An existing checkout's manifest/revision takes precedence»;
# ported from positron-remote src/agent.ts CHECKOUT_SCRIPT, readCheckout, restoredVolume, src/repository.ts
# checkRepository, manifestImage, src/validate.ts checkCommit, checkImage).
#
#   source "$FNKC_LIB/config.sh"; config_require ...   first: images.sh reads allowedImages
#   source "$FNKC_LIB/checkout.sh"                     sources images.sh (and through it docker.sh and lock.sh)
#
#   checkout_read <user> <project> <image id> <dir> [<repository>]
#       the caller holds the project's lock. Prints {"repository","revision","image"} of the checkout in the project
#       volume, or nothing when there is no checkout yet (no volume, an empty one, or an initialization not ready for
#       promotion). Anything else dies with the reason: a volume with a restored archive or not the user's, a
#       checkout that cannot be read (timeout, a file that is not regular or over 64 KiB, a non-empty volume without
#       .git), a remote, HEAD or container.json that does not pass its check, an image not in allowedImages, or (with
#       <repository>) a checkout of another repository. <dir> is a private folder for the helper's output (the
#       request's FNKC_REQ_DIR). Call it in a background job or a subshell when a refusal must not end the caller.
#
# The volume is read with <image id> (sha256:<64 hex>), an image the host already runs or trusts, never a proposed
# one: in an unprivileged read helper (docker.sh run_helper; uid 1000, no network, read-only root, no capabilities)
# that mounts the volume read-only at /work and runs CHECKOUT_SCRIPT with sh. git only reads the configuration and
# HEAD; no hook, no configured helper runs. The helper's output is untrusted (the user controls the volume): its size
# is capped and every value is checked before use.

[[ -n "${FNKC_CHECKOUT_LOADED:-}" ]] && return 0
FNKC_CHECKOUT_LOADED=1

# shellcheck source=server/lib/images.sh
source "$FNKC_LIB/images.sh"

# How long reading a checkout may take (CHECKOUT_READ_MS): a few small files, under the project's lock.
readonly CHECKOUT_READ_SECONDS=20
# The helper prints two lines and one file of at most 64 KiB; anything much larger is refused before it is read.
readonly CHECKOUT_OUTPUT_MAX=135168
# The checkout's origin, HEAD and container.json, or a ready initialization's request and manifest. Files
# must be regular (no symlinks, FIFOs or devices) and at most 64 KiB. Exit 44 means no checkout yet.
# Exit 45 carries a project diagnostic on stdout, separately from the Docker CLI's stderr.
IFS= read -r -d '' CHECKOUT_SCRIPT <<'FNKC_CHECKOUT_SCRIPT' || true
checkout_error() {
  printf '@@fnkc:checkout-error %.500s\n' "$1"
  exit 45
}

check_project_file() {
  file="$1"
  if [ ! -f "$file" ] || [ -L "$file" ]; then checkout_error "$file is not a regular file"; fi
  size=$(wc -c 2>/dev/null <"$file") || checkout_error "cannot read $file"
  if [ "$size" -gt 65536 ]; then checkout_error "$file is too large (over 64 KiB)"; fi
}

if [ -d /work/.fnkc-init ]; then
  [ -f /work/.fnkc-init/ready ] || exit 44
  check_project_file /work/.fnkc-init/request
  request=$(head -c 65536 /work/.fnkc-init/request 2>/dev/null) ||
    checkout_error 'cannot read /work/.fnkc-init/request'
  manifest=/work/.fnkc-init/repo/container.json
  if [ -e /work/container.json ] || [ -L /work/container.json ]; then manifest=/work/container.json; fi
  check_project_file "$manifest"
  printf '%s\n' "$request" | sed -n '1,2p'
  head -c 65536 "$manifest"
  exit
fi
if [ ! -d /work/.git ]; then
  entries=$(ls -A /work 2>/dev/null) || checkout_error 'cannot list the project volume'
  [ -n "$entries" ] || exit 44
  checkout_error 'nonempty project volume has no .git directory'
fi
origin=$(git -C /work config --get remote.origin.url 2>&1) ||
  checkout_error "${origin:-cannot read the checkout's Git origin}"
head=$(git -C /work rev-parse --verify HEAD 2>&1) ||
  checkout_error "${head:-cannot read the checkout's Git HEAD}"
check_project_file /work/container.json
printf '%s\n' "$origin" "$head"
head -c 65536 /work/container.json
FNKC_CHECKOUT_SCRIPT
readonly CHECKOUT_SCRIPT
# jq filters over the helper's raw output (-R -s): its non-blank lines; a value with control characters as "?".
readonly CHECKOUT_LINES_JQ='split("\n") | map(select(test("\\S")))'
readonly CHECKOUT_PRINTABLE_JQ='explode | map(if . < 32 or . == 127 then 63 else . end) | implode'
# Options of the helpers that read a user's volumes (READ_HELPER), after docker.sh HELPER_OPTIONS.
readonly -a CHECKOUT_READ_HELPER=(--user 1000:1000 --pids-limit 64 --memory 256m)

# _checkout_volume <user> <project> <volume>: prints "present" when the volume is there and may be read, "absent"
# when it does not exist; dies for a restored archive, a volume that is not the user's project volume, or a failing
# docker. Call it in "$(...)" as an assignment.
_checkout_volume() {
  local user="$1" project="$2" volume="$3"
  docker_capture -t 30 -- volume inspect -- "$volume"
  if ((DOCKER_STATUS != 0)); then
    if ((DOCKER_STATUS != 124)) && _docker_only_missing; then
      printf 'absent\n'
      return 0
    fi
    refuse "cannot inspect project volume: $(_docker_why)"
  fi
  jq -e 'type == "array" and length == 1 and (.[0] | type) == "object"' <<<"$DOCKER_OUT" >/dev/null 2>&1 ||
    die "cannot inspect project volume: unexpected answer from docker volume inspect $volume"
  if jq -e --arg r "$LABEL_RESTORE" '.[0].Labels // {} | objects | has($r)' <<<"$DOCKER_OUT" >/dev/null; then
    refuse "refusing volume $volume: it holds a restored archive (label $LABEL_RESTORE), not the project's own data; ask an administrator to inspect and remove it (docs/operations.md, restore)"
  fi
  is_owned volume "$user" "$project" "$DOCKER_OUT" || refuse "refusing volume not owned by this user/project: $volume"
  printf 'present\n'
}

checkout_read() {
  local user="${1-}" project="${2-}" ref="${3-}" dir="${4-}" repository="${5-}" volume size origin head image found why
  local error_prefix='@@fnkc:checkout-error '
  check_user "$user"
  check_project "$project"
  is_match 'sha256:[0-9a-f]{64}' "$ref" 71 || die "checkout_read: invalid image ID"
  [[ -d "$dir" ]] || die "checkout_read: no folder $dir"
  volume="$(project_volume "$user" "$project" project)"
  found="$(_checkout_volume "$user" "$project" "$volume")"
  [[ "$found" == present ]] || return 0

  run_helper -o "$dir/checkout.out" -e "$dir/checkout.err" read "$user" "$project" "$CHECKOUT_READ_SECONDS" '0 44 45' -- \
    "${CHECKOUT_READ_HELPER[@]}" -v "$volume:/work:ro" --entrypoint sh -- "$ref" -c "$CHECKOUT_SCRIPT"
  ((HELPER_STATUS != 44)) || return 0
  ((HELPER_STATUS != 124)) || refuse "cannot read existing checkout: timed out after $CHECKOUT_READ_SECONDS s"
  if ((HELPER_STATUS != 0)); then
    DOCKER_STATUS="$HELPER_STATUS" DOCKER_ERR="$(tail -c 2000 -- "$dir/checkout.err")"
    if ((HELPER_STATUS == 45)); then
      # Read only the bounded diagnostic, even if the helper writes unexpected output.
      IFS= read -r -n "$((${#error_prefix} + 500))" why <"$dir/checkout.out" || true
      if [[ "$why" == "$error_prefix"?* ]]; then
        if [[ -n "$DOCKER_ERR" ]]; then _docker_why >/dev/null; fi
        refuse "cannot read existing checkout: $(_fnkc_oneline "${why#"$error_prefix"}")"
      fi
    fi
    refuse "cannot read existing checkout: $(_docker_why)"
  fi
  size="$(wc -c <"$dir/checkout.out")"
  ((${size//[^0-9]/} <= CHECKOUT_OUTPUT_MAX)) || refuse "cannot read existing checkout: its output is too large"

  # origin, HEAD, then container.json (checkout.stdout.trim().split('\n')), split by jq in linear time (bash pattern
  # removal on long hostile text is quadratic). Blank lines are skipped; control characters in origin and HEAD
  # become "?" (refused by their patterns), the manifest goes to a file as it is.
  jq -Rsj "$CHECKOUT_LINES_JQ"' | .[2:] | join("\n")' <"$dir/checkout.out" >"$dir/checkout.manifest"
  origin="$(jq -Rsr "$CHECKOUT_LINES_JQ"' | .[0] // "" | '"$CHECKOUT_PRINTABLE_JQ" <"$dir/checkout.out")"
  head="$(jq -Rsr "$CHECKOUT_LINES_JQ"' | .[1] // "" | '"$CHECKOUT_PRINTABLE_JQ" <"$dir/checkout.out")"
  grammar_value repository "$origin" || refuse "${GRAMMAR_ERROR:0:500}"
  origin="$GRAMMAR_VALUE"
  if [[ -n "$repository" && "$origin" != "$repository" ]]; then
    refuse "the checkout of $project on this host belongs to another repository ($origin)"
  fi
  grammar_value commit "$head" || refuse "${GRAMMAR_ERROR:0:500}"
  head="$GRAMMAR_VALUE"
  # One JSON value whose image is a string without control characters (manifestImage); images_check does the rest.
  jq -e -s 'length == 1' <"$dir/checkout.manifest" >/dev/null 2>&1 || refuse 'container.json is not valid JSON'
  image="$(jq -r -s '.[0] | objects | .image | strings | select(explode | all(. > 31 and . != 127))' \
    <"$dir/checkout.manifest")" || image=''
  [[ -n "$image" ]] || refuse 'container.json must contain an image digest'
  images_check "$image"
  jq -cn --arg repository "$origin" --arg revision "$head" --arg image "$image" \
    '{repository: $repository, revision: $revision, image: $image}'
}
