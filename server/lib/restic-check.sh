#!/usr/bin/env bash
# Sourced by the installer and admin status. Backups are optional.
warn_if_restic_unavailable() {
  local restic_bin version reason version_re='^restic[[:blank:]]+v?([0-9]{1,6})\.([0-9]{1,6})\.[0-9]{1,6}([[:blank:]]|$)'
  # volume-backup.sh also searches these local installation directories when run as root.
  if ! restic_bin="$(PATH="/usr/local/sbin:/usr/local/bin:$PATH" type -P restic)"; then
    reason="restic is missing"
  elif ! version="$(timeout 5s "$restic_bin" version 2>/dev/null)" || [[ ! "$version" =~ $version_re ]]; then
    reason="could not read the restic version"
  elif ((10#${BASH_REMATCH[1]} == 0 && 10#${BASH_REMATCH[2]} < 17)); then
    reason="the installed restic is too old"
  else
    return 0
  fi
  printf 'Warning: %s. Install restic 0.17 or newer for volume backups.\n' "$reason" >&2
}
