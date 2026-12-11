#!/usr/bin/env bash
# extensions.sh: the project's extensions volume prepared before its container starts (ported from positron-remote
# src/positron-server.ts prepareExtensions and its EXTENSIONS_* scripts; docs/spec.md «Lifecycle»).
#
#   source "$FNKC_LIB/extensions.sh"    after config_require and request.sh (info, warn, refuse); sources container.sh
#
#   prepare_extensions <user> <project> <image id> <arch> <volume> <version> <commit>
#       install Positron's bundled extensions into the volume, except those whose id starts with an entry of
#       skipExtensions, and write .version so Positron does not install them again; nothing when skipExtensions is
#       empty (Positron's own bootstrap installs everything). Done once per volume, Positron version and skip list
#       (remembered in the volume's .fnkc-ctl).
#
# The caller holds the project lock (run_helper) and has created the volume with the project's labels
# (ensure_volumes): a helper's -v would otherwise create it without them. Called only before a container starts
# (created, replaced or stopped), never for a running one, so a reconnect never waits for the helpers.
#
# The volume is the user's (mounted read-write in their container): its .fnkc-ctl is read only if it is a regular
# file, at most 4 KiB, and every helper is bounded (run_helper: no network, no capabilities, read-only image,
# deadline). The user can make the ownership step or the preparation fail or run out of time (millions of files, a
# FIFO where Positron's command line reads): then the start goes on with a warning and without the preparation, and
# the next start of the stopped project tries again (.fnkc-ctl is written only at the end). Only a failed state
# check and an ownership step that could not give /ext itself to the analyst fail the start.
#
# Old volumes (one per Positron commit) are not pruned, as in positron-remote: a stopped container may still mount
# the previous one, and they are removed with the project (removal.sh).

# shellcheck shell=bash
[[ -n "${FNKC_EXTENSIONS_LOADED:-}" ]] && return 0
FNKC_EXTENSIONS_LOADED=1

# shellcheck source=server/lib/container.sh
source "${FNKC_LIB:?FNKC_LIB is not set}/container.sh"

# The ownership step's seccomp profile: Docker's default profile (moby/profiles seccomp/v0.3.0) with
# name_to_handle_at and open_by_handle_at refused (EPERM). It ships in each release next to fnkc-ctl, so a start uses
# the profile of its own release.
: "${FNKC_EXT_SECCOMP:=$FNKC_LIB/../ext-owner-seccomp.json}"

# Deadlines in seconds (positron-server.ts EXTENSIONS_*_MS): reading .fnkc-ctl, giving the volume to the analyst,
# installing the bundled extensions one by one.
readonly EXT_CHECK_SECS=20 EXT_OWNER_SECS=60 EXT_PREPARE_SECS=300
# How much of a helper's stderr goes into a message, and how many lines of the preparation are shown.
readonly EXT_ERR_CHARS=2000 EXT_PROGRESS_LINES=100

# Prints the volume's .fnkc-ctl if it is a regular file (else nothing: the volume is prepared again).
# shellcheck disable=SC2016 # run by sh in the helper
readonly EXT_CHECK='f=/ext/.fnkc-ctl; if [ -f "$f" ] && [ ! -L "$f" ]; then head -c 4096 "$f"; fi'

# Gives the volume to the analyst, as root with no capabilities but CHOWN and DAC_READ_SEARCH: a new volume belongs
# to root, and an interrupted preparation may have left root's files. DAC_READ_SEARCH lets find enter the analyst's
# mode-700 directories that hold such files; nothing but chown runs. It also allows open_by_handle_at, which opens
# any file of the host's filesystem by its handle: the step runs under the seccomp profile above, which refuses it.
# Symlinks are changed themselves (-h), never followed, and the helper's own files are read-only, so a path the user
# swaps meanwhile reaches nothing but their volume. /ext itself is changed first, so it is the analyst's even when
# find runs out of time. Run from / (--workdir), not the image's working directory (the analyst's home).
readonly EXT_OWNER='chown 1000:1000 /ext && { find /ext -xdev \( ! -user 1000 -o ! -group 1000 \) -exec chown -h 1000:1000 {} + || true; }'

# Prints the uid that owns /ext (after an ownership step that ran out of time: 1000 if it changed /ext itself).
readonly EXT_OWNER_CHECK='stat -c %u /ext'

# Prepares the volume as the analyst (who owns it after EXT_OWNER), with no capabilities. $1 the Positron server's
# directory, $2 the state to write into .fnkc-ctl ("<version>;<skip list>"), $3 the skip list, space-separated.
# shellcheck disable=SC2016 # run by sh in the helper
readonly EXT_SCRIPT='set -e
B="$1"; E=/ext; want="$2"; skip="$3"
cur=; if [ -f "$E/.fnkc-ctl" ] && [ ! -L "$E/.fnkc-ctl" ]; then cur="$(head -c 4096 "$E/.fnkc-ctl")"; fi
[ "$cur" = "$want" ] && exit 0
cli() { HOME=/tmp "$B/bin/positron-server" --extensions-dir "$E" "$@"; }
skipped() { id="$(echo "$1" | tr "[:upper:]" "[:lower:]")"; for p in $skip; do case "$id" in "$p"*) return 0 ;; esac; done; return 1; }
for f in "$B"/extensions/bootstrap/*.vsix; do
  [ -e "$f" ] || continue
  id="$(basename "$f" .vsix | sed "s/-[0-9][^-]*$//")"
  if skipped "$id"; then continue; fi
  cli --install-extension "$f" >/dev/null 2>&1 || { echo "could not install $id" >&2; exit 1; }
done
for id in $(cli --list-extensions 2>/dev/null); do
  if skipped "$id"; then cli --uninstall-extension "$id" >/dev/null 2>&1 && echo "removed $id" >&2 || true; fi
done
rm -f "$E/.version" "$E/.fnkc-ctl"
printf "%s" "${want%%;*}" > "$E/.version"
printf "%s" "$want" > "$E/.fnkc-ctl"'

# _ext_err <file>: the end of a helper's stderr for a message, or its exit status when it printed nothing.
_ext_err() {
  local text
  text="$(tail -c "$EXT_ERR_CHARS" -- "$1" 2>/dev/null)" || text=''
  [[ "$text" =~ [^[:space:]] ]] || text="exit status $HELPER_STATUS"
  printf '%s' "$text"
}

# _ext_helper <what> <secs> <exited> <args...>: run_helper of kind ext for _EXT_USER/_EXT_PROJECT with the platform
# options first; stdout and stderr in $_EXT_DIR/out and err. A timeout fails the start with "could not <what>".
_ext_helper() {
  local what="$1" secs="$2" exited="$3"
  shift 3
  run_helper -o "$_EXT_DIR/out" -e "$_EXT_DIR/err" ext "$_EXT_USER" "$_EXT_PROJECT" "$secs" "$exited" -- \
    --platform "$_EXT_PLATFORM" "$@"
  ((HELPER_STATUS != 124)) || refuse "could not $what: timed out after $secs s"
}

# _ext_without <why...>: the start goes on without the preparation.
_ext_without() {
  warn "$*; starting without preparing the extensions volume (the next Open after a stop tries again)"
}

prepare_extensions() {
  local user="${1-}" project="${2-}" image="${3-}" arch="${4-}" volume="${5-}" version="${6-}" commit="${7-}"
  local want state uid why line n=0
  local -a list=() privileges=()
  check_user "$user"
  check_project "$project"
  [[ "$image" =~ ^sha256:[0-9a-f]{64}$ ]] || die "prepare_extensions: not an image ID"
  case "$arch" in
    x64) _EXT_PLATFORM=linux/amd64 ;;
    arm64) _EXT_PLATFORM=linux/arm64 ;;
    *) die "prepare_extensions: invalid architecture" ;;
  esac
  is_project_object_name volume "$user" "$project" "$volume" && [[ "$volume" == "$FNKC_PREFIX-ext-"* ]] ||
    die "prepare_extensions: not this project's extensions volume"
  _container_value version "$version"
  _container_value commit "$commit"
  ((${#CFG_SKIP_EXTENSIONS[@]})) || return 0
  mapfile -t list < <(for line in "${CFG_SKIP_EXTENSIONS[@]}"; do printf '%s\n' "${line,,}"; done | LC_ALL=C sort)
  for line in "${list[@]}"; do
    [[ "$line" =~ ^[a-z0-9._-]+$ ]] || die "prepare_extensions: invalid skipExtensions entry"
  done
  printf -v want '%s,' "${list[@]}"
  want="$version;${want%,}"
  _EXT_USER="$user" _EXT_PROJECT="$project"
  _EXT_DIR="$(mktemp -d -- "${FNKC_REQ_DIR:-${TMPDIR:-/tmp}}/ext.XXXXXX")" || refuse 'cannot create helper output files'

  _ext_helper "read the extensions volume's state" "$EXT_CHECK_SECS" 0 --user 1000:1000 --memory 64m \
    --pids-limit 16 -v "$volume:/ext:ro" --entrypoint sh "$image" -c "$EXT_CHECK"
  state=''
  IFS= read -r -d '' state <"$_EXT_DIR/out" || true
  if ((HELPER_STATUS == 0)) && [[ "$state" == "$want" ]]; then return 0; fi
  info 'Preparing Positron extensions for your containers (once per Positron version)'

  # Without the profile (a fnkc-ctl copied without its release), DAC_READ_SEARCH is not given: /ext and what find
  # can reach still go to the analyst, root's files in the analyst's closed directories keep their owner.
  if [[ -f "$FNKC_EXT_SECCOMP" && -r "$FNKC_EXT_SECCOMP" ]]; then
    privileges=(--cap-add CHOWN --cap-add DAC_READ_SEARCH --security-opt "seccomp=$FNKC_EXT_SECCOMP")
  else
    warn "ext-owner-seccomp.json is not installed next to fnkc-ctl (reinstall it with install.sh): giving the" \
      "extensions volume to the analyst without DAC_READ_SEARCH, so root's files in the analyst's closed directories" \
      "keep their owner"
    privileges=(--cap-add CHOWN)
  fi
  run_helper -o "$_EXT_DIR/out" -e "$_EXT_DIR/err" ext "$user" "$project" "$EXT_OWNER_SECS" "0 1" -- \
    --platform "$_EXT_PLATFORM" --user 0:0 "${privileges[@]}" --workdir / --memory 128m --pids-limit 16 \
    -v "$volume:/ext" --entrypoint sh "$image" -c "$EXT_OWNER"
  if ((HELPER_STATUS == 124)); then
    # Killed (out of time): whether it changed /ext itself, its first command, is checked, as the analyst.
    why="timed out after $EXT_OWNER_SECS s"
    _ext_helper "check the extensions volume's owner" "$EXT_CHECK_SECS" 0 --user 1000:1000 --memory 64m \
      --pids-limit 16 -v "$volume:/ext:ro" --entrypoint sh "$image" -c "$EXT_OWNER_CHECK"
    uid=''
    if ((HELPER_STATUS == 0)); then IFS= read -r uid <"$_EXT_DIR/out" || true; fi
    if [[ "$uid" != 1000 ]]; then
      if [[ "$uid" =~ ^[0-9]{1,10}$ ]]; then
        refuse "could not give the extensions volume to the analyst: $why, and /ext belongs to uid $uid"
      fi
      refuse "could not give the extensions volume to the analyst: $why, and /ext could not be checked:" \
        "$(_ext_err "$_EXT_DIR/err")"
    fi
    _ext_without "could not give the extensions volume to the analyst: $why"
    return 0
  fi
  ((HELPER_STATUS == 0)) ||
    refuse "could not give the extensions volume to the analyst: $(_ext_err "$_EXT_DIR/err")"

  run_helper -o "$_EXT_DIR/out" -e "$_EXT_DIR/err" ext "$user" "$project" "$EXT_PREPARE_SECS" "0 1" -- \
    --platform "$_EXT_PLATFORM" --user 1000:1000 --memory 1g --pids-limit 128 \
    --tmpfs /tmp:rw,nosuid,nodev,size=256m,mode=1777 -v "$volume:/ext" \
    --entrypoint sh "$image" -c "$EXT_SCRIPT" sh "$SERVER_DATA_DIR/bin/$commit" "$want" "${list[*]}"
  while { IFS= read -r line || [[ -n "$line" ]]; } && ((n++ < EXT_PROGRESS_LINES)); do
    info "  $line"
  done <"$_EXT_DIR/err"
  if ((HELPER_STATUS == 124)); then
    _ext_without "could not prepare extensions: timed out after $EXT_PREPARE_SECS s; stop the project and open it" \
      "again to continue (installed extensions are kept)"
  elif ((HELPER_STATUS != 0)); then
    _ext_without "could not prepare extensions: $(_ext_err "$_EXT_DIR/err")"
  fi
  return 0
}
