#!/usr/bin/env bash
# sudo /opt/fnkc-ctl-sh/fnkc-ctl admin status [--account <name>] [--agent-config <file>] [--sizes] [--json]
#
# Every user's projects on this host, also those of users removed since (state, last start, memory, image, Positron,
# volumes), the host's memory against the limits, the installed releases (each file checked against its MANIFEST,
# an unfinished release switch) and the restore staging volumes left by volume-backup.sh restore
# (server/lib/status.sh). --sizes adds volume sizes (docker system df -v: slow on a full disk); --json prints the
# document instead of text. Read-only: no lock, no journal line.
# Ported from positron-remote src/admin-status.ts and src/cli.ts (admin status).

FNKC_LIB="${FNKC_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)}"
# shellcheck source=server/lib/users.sh
source "$FNKC_LIB/users.sh"

usage='usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin status [--account <name>] [--agent-config <file>] [--sizes] [--json]'
users_setup "$usage" 'sizes json' "$@"
((${#USERS_ARGS[@]} == 0)) || die "$usage"
# shellcheck source=server/lib/status.sh
source "$FNKC_LIB/status.sh"
status_show
