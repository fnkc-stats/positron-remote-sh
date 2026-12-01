#!/usr/bin/env bash
# volume-backup.sh: the operator's one-off encrypted copy of a stopped project's volume into restic, and its restore
# into a staging volume for inspection (docs/spec.md «Admin and install»; reference/operations.md, section on backups;
# ported from positron-remote ctl/server/volume-backup.sh).
#
#   volume-backup.sh [--account <name>] [--agent-config <file>] backup <volume> <repository@sha256:...>
#   volume-backup.sh [--account <name>] [--agent-config <file>] restore <snapshot> <archive> fnkcsh.restore.<name> \
#     <repository@sha256:...>
#
# Run as root (or as the gateway account) on the host, with restic 0.17 or newer and RESTIC_REPOSITORY and its
# password source in the environment; the restic credentials never leave the host. Exit status 2: usage or a refused
# argument, nothing done; 1: a failed step.
#
# backup: <volume> must be one of a project's volumes (fnkcsh-<user>-<project>-project|data|library or
#   fnkcsh-ext-<user>-<project>-<arch>-<12 hex>). Under that project's lock (the one starts and stops take), it refuses
#   a volume any container uses, then restic saves the tar stream of a read-only helper as <volume>.tar, tagged
#   fnkcsh and <volume>. --stdin-from-command makes restic wait for the helper's exit status: a failed tar saves no
#   snapshot.
# restore: only into a new volume fnkcsh.restore.<name>, a namespace no project object can match (every project name
#   starts "fnkcsh-"), labelled fnkcsh.restore=<snapshot>:<archive>, which the gateway never opens, lists as a
#   project's or deletes (server/lib/names.sh). Under lock restore-<name>, an existing target is refused; a failed or
#   interrupted restore removes the target it created, so the same command can be retried.
#
# The helper reads private files, so it runs only Docker's immutable image ID that `fnkc-ctl admin resolve-image`
# prints for the given digest (allowed repository, provenance if required, moved-tag check), from this script's own
# release, not through the `current` link an install may switch meanwhile. As the account (tests), FNKC_CTL may name
# another fnkc-ctl; as root it is ignored, as is every other FNKC_* variable, and PATH is fixed.
set -euo pipefail
shopt -s inherit_errexit
umask 077

_vb_ctl=''
((EUID == 0)) || _vb_ctl="${FNKC_CTL-}"
for _vb_v in $(compgen -v FNKC_ || true); do unset "$_vb_v"; done
unset _vb_v
((EUID != 0)) || PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
FNKC_ROOT="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
FNKC_LIB="$FNKC_ROOT/lib"
FNKC_LOG_TAG=fnkc-ctl-sh
FNKC_LOG=stderr
[[ -n "$_vb_ctl" ]] || _vb_ctl="$FNKC_ROOT/fnkc-ctl"
# shellcheck source=server/lib/core.sh
source "$FNKC_LIB/core.sh"
# shellcheck source=server/lib/users.sh
source "$FNKC_LIB/users.sh"

readonly VB_USAGE='usage: volume-backup.sh [--account <name>] [--agent-config <file>] backup <volume> <repository@sha256:...> | restore <snapshot> <archive> fnkcsh.restore.<name> <repository@sha256:...>'
readonly VB_IMAGE_RE='[a-z0-9][a-z0-9./:_-]+@sha256:[0-9a-f]{64}'
readonly VB_RESTORE_RE='fnkcsh\.restore\.([A-Za-z0-9][A-Za-z0-9_.-]{0,127})'
readonly VB_SNAPSHOT_RE='[0-9a-f]{8,64}'
readonly VB_ARCHIVE_RE='(/[A-Za-z0-9_][A-Za-z0-9._-]{0,254})+'
# The helper's limits and isolation: no network, read-only root, no privileges beyond the capabilities each needs.
readonly -a VB_HELPER=(--rm --pull never --network none --read-only --memory 256m --cpus 1 --pids-limit 64
  --cap-drop ALL --security-opt no-new-privileges)

usage() { die_status 2 "$VB_USAGE"; }

account=fnkcsh file=''
args=()
while (($#)); do
  case "$1" in
    --account | --agent-config)
      (($# >= 2)) || usage
      if [[ "$1" == --account ]]; then account="$2"; else file="$2"; fi
      shift 2
      ;;
    --)
      shift
      args+=("$@")
      break
      ;;
    -*) usage ;;
    *)
      args+=("$1")
      shift
      ;;
  esac
done
((${#args[@]})) || usage

# volume_project <volume>: print "<user> <project>" when <volume> is one of that project's volumes, else fail.
volume_project() {
  local v="$1" rest user project
  is_match '[A-Za-z0-9][A-Za-z0-9_.-]*' "$v" 200 && [[ "$v" == fnkcsh-* ]] || return 1
  rest="${v#fnkcsh-}"
  # fnkcsh-<user>-<project>-<kind>: the user ends at the first "-" (letters and digits only).
  user="${rest%%-*}" project="${rest#*-}"
  project="${project%-*}"
  if is_project_object_name volume "$user" "$project" "$v"; then
    printf '%s %s\n' "$user" "$project"
    return 0
  fi
  # fnkcsh-ext-<user>-<project>-<arch>-<12 hex>
  [[ "$rest" == ext-* ]] || return 1
  rest="${rest#ext-}"
  user="${rest%%-*}" project="${rest#*-}"
  project="${project%-*-*}"
  is_project_object_name volume "$user" "$project" "$v" || return 1
  printf '%s %s\n' "$user" "$project"
}

# The options for users_setup and fnkc-ctl: the account and settings this run uses.
opts=(--account "$account")
[[ -z "$file" ]] || opts+=(--agent-config "$file")

# setup: restic, the account, the settings and the lock directory (users.sh); root or the account only.
setup() {
  command -v restic >/dev/null ||
    die_status 2 'Install restic (0.17 or newer) and configure RESTIC_REPOSITORY and its password source.'
  [[ -n "${RESTIC_REPOSITORY-}" ]] || die_status 2 'set RESTIC_REPOSITORY to an encrypted off-host restic repository'
  users_setup "$VB_USAGE" '' "${opts[@]}"
  ((EUID == 0 || EUID == USERS_UID)) || die "volume-backup.sh must run as root"
}

# helper_image <repository@sha256:...>: the image ID fnkc-ctl verified for it.
helper_image() {
  local id
  id="$("$_vb_ctl" admin resolve-image "${opts[@]}" -- "$1")" || die "image $1 cannot be used for the helper"
  is_match 'sha256:[0-9a-f]{64}' "$id" 71 || die "unexpected image ID for $1"
  printf '%s\n' "$id"
}

do_backup() {
  local volume="$1" image="$2" id running
  id="$(helper_image "$image")"
  docker volume inspect -- "$volume" >/dev/null || die "no volume $volume"
  running="$(docker ps -q --filter "volume=$volume")" || die 'cannot list the containers using this volume'
  [[ -z "$running" ]] || die 'Stop all containers using this volume before backing up.'
  restic backup --stdin-from-command --stdin-filename "$volume.tar" --tag fnkcsh --tag "$volume" -- \
    docker run "${VB_HELPER[@]}" --cap-add DAC_OVERRIDE \
    --mount "type=volume,source=$volume,target=/source,readonly" --entrypoint tar -- "$id" -C /source -cpf - . ||
    die "backup of $volume failed; no snapshot was saved"
}

VB_CREATED=''
_vb_remove_partial() {
  [[ -n "$VB_CREATED" ]] || return 0
  docker volume rm -- "$VB_CREATED" >/dev/null 2>&1 ||
    printf '%s: Remove the incomplete volume %s before retrying: docker volume rm %s\n' "$FNKC_LOG_TAG" \
      "$VB_CREATED" "$VB_CREATED" >&2
}

do_restore() {
  local snapshot="$1" archive="$2" volume="$3" image="$4" id
  id="$(helper_image "$image")"
  docker info >/dev/null || die 'docker is not available'
  if docker volume inspect -- "$volume" >/dev/null 2>&1; then
    die 'Restore target already exists; choose a new volume.'
  fi
  # The target this run creates holds only a part of the archive until the restore succeeds: a failure or an
  # interruption removes it (still under the lock).
  trap _vb_remove_partial EXIT
  VB_CREATED="$volume"
  docker volume create --label "fnkcsh.restore=$snapshot:$archive" -- "$volume" >/dev/null ||
    die "cannot create volume $volume"
  # tar -xp as root needs only CHOWN (owners), FOWNER (modes and times of files it does not own) and DAC_OVERRIDE
  # (writing into directories it does not own). FOWNER lets tar put setuid/setgid bits back after chown, so the same
  # helper then strips them: a restored volume never carries set-ID files.
  if ! restic dump -- "$snapshot" "$archive" |
    docker run -i "${VB_HELPER[@]}" --cap-add CHOWN --cap-add FOWNER --cap-add DAC_OVERRIDE \
      --mount "type=volume,source=$volume,target=/restore" --entrypoint sh -- "$id" \
      -c 'tar -C /restore -xpf - && find /restore -xdev -perm /6000 -exec chmod ug-s {} +'; then
    die "Restore failed; the incomplete volume $volume is removed. Check the snapshot and archive name, then retry."
  fi
  VB_CREATED=''
  printf 'Restored into %s; inspect it read-only, then remove it (a restored volume is never opened as a project).\n' \
    "$volume"
}

case "${args[0]}" in
  backup)
    ((${#args[@]} == 3)) || usage
    volume="${args[1]}" image="${args[2]}"
    owner="$(volume_project "$volume")" ||
      die_status 2 "Back up only a project's volume (fnkcsh-<user>-<project>-project|data|library or fnkcsh-ext-…): $(_fnkc_oneline "${volume:0:200}")"
    is_match "$VB_IMAGE_RE" "$image" 300 || die_status 2 "the helper image must be <repository>@sha256:<64 hex>"
    setup
    lock="$(project_lock "${owner% *}" "${owner#* }")"
    with_lock -m "waiting for another operation on this project" "$lock" "$FNKC_LOCK_TIMEOUT" -- \
      do_backup "$volume" "$image"
    ;;
  restore)
    ((${#args[@]} == 5)) || usage
    snapshot="${args[1]}" archive="${args[2]}" volume="${args[3]}" image="${args[4]}"
    if ! is_match "$VB_RESTORE_RE" "$volume" 160; then
      die_status 2 "Restore only into a new staging volume fnkcsh.restore.<name> (for example fnkcsh.restore.anna-<project>-<date>), never a project's volume name: $(_fnkc_oneline "${volume:0:200}")"
    fi
    is_match "$VB_SNAPSHOT_RE" "$snapshot" 64 || die_status 2 "the snapshot must be a restic snapshot ID (hex)"
    is_match "$VB_ARCHIVE_RE" "$archive" 512 || die_status 2 "the archive must be a path in the snapshot, as restic ls prints it"
    is_match "$VB_IMAGE_RE" "$image" 300 || die_status 2 "the helper image must be <repository>@sha256:<64 hex>"
    setup
    with_lock "restore-${volume#fnkcsh.restore.}" "$FNKC_LOCK_TIMEOUT" -- \
      do_restore "$snapshot" "$archive" "$volume" "$image"
    ;;
  *) usage ;;
esac
