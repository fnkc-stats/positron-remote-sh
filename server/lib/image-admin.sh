# shellcheck shell=bash disable=SC2034 # IMAGE_ADMIN_* are read by the admin scripts
# image-admin.sh: the setup shared by the image admin commands (server/admin/resolve-image.sh, record-image.sh).
#
#   image_admin_setup <usage> <args...>
#       parses [--account <name>] [--agent-config <file>] [--] <image> (dies with <usage> on anything else), finds
#       the gateway account (getent passwd; default fnkcsh), loads the settings with defaults under its home, takes
#       the lock directory from lockDir and sources images.sh. Sets IMAGE_ADMIN_IMAGE (the argument, unchecked),
#       IMAGE_ADMIN_ACCOUNT, IMAGE_ADMIN_UID, IMAGE_ADMIN_GID, and IMAGES_RUN_AS: as root, setpriv to the account (the
#       records and locks belong to it); as the account itself, nothing.
#   image_admin_as_account <command...>   run a command as the account (root) or as is (the account); anyone else
#                                         dies with "admin commands require root"
#   image_admin_by                        $SUDO_USER when it is a plausible login name (journal `by`), else nothing

# shellcheck source=server/lib/config.sh
source "${FNKC_LIB:?FNKC_LIB is not set}/config.sh"

IMAGE_ADMIN_IMAGE='' IMAGE_ADMIN_ACCOUNT='' IMAGE_ADMIN_UID='' IMAGE_ADMIN_GID=''

image_admin_as_account() {
  if ((EUID == 0)); then
    setpriv --reuid="$IMAGE_ADMIN_UID" --regid="$IMAGE_ADMIN_GID" --clear-groups -- "$@"
  elif ((EUID == IMAGE_ADMIN_UID)); then
    "$@"
  else
    die "admin commands require root"
  fi
}

image_admin_by() {
  local by="${SUDO_USER-}"
  ! is_match '[A-Za-z0-9_][A-Za-z0-9_.@-]{0,63}' "$by" 64 || printf '%s\n' "$by"
}

image_admin_setup() {
  local usage="$1" account=fnkcsh file='' entry name uid gid home
  local -a args=()
  shift
  while (($#)); do
    case "$1" in
      --account | --agent-config)
        (($# >= 2)) || die "$usage"
        if [[ "$1" == --account ]]; then account="$2"; else file="$2"; fi
        shift 2
        ;;
      --)
        shift
        args+=("$@")
        break
        ;;
      -*) die "$usage" ;;
      *)
        args+=("$1")
        shift
        ;;
    esac
  done
  ((${#args[@]} == 1)) || die "$usage"
  IMAGE_ADMIN_IMAGE="${args[0]}"

  require_match "account name" "$FNKC_ACCOUNT_RE" "$account" 32
  entry="$(getent passwd -- "$account")" || die "no user account '$account' on this machine (see server/install.sh)"
  IFS=: read -r name _ uid gid _ home _ <<<"$entry"
  [[ "$name" == "$account" ]] || die "no user account '$account' on this machine (see server/install.sh)"
  is_uint "$uid" && is_uint "$gid" || die "account $account: unexpected passwd entry"
  ((uid != 0)) || die "account $account is root: the gateway account must be an ordinary user"
  is_match '/[A-Za-z0-9._/-]*' "$home" 4096 || die "account $account has no plain absolute home directory"
  IMAGE_ADMIN_ACCOUNT="$account" IMAGE_ADMIN_UID="$uid" IMAGE_ADMIN_GID="$gid"

  config_require "$file" "$home"
  FNKC_LOCK_DIR="$CFG_LOCK_DIR"
  # shellcheck source=server/lib/images.sh
  source "$FNKC_LIB/images.sh"
  if ((EUID == 0)); then
    IMAGES_RUN_AS=(setpriv --reuid="$uid" --regid="$gid" --clear-groups --)
  fi
}
