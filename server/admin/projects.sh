#!/usr/bin/env bash
# sudo /opt/fnkc-ctl-sh/fnkc-ctl admin projects [--account <name>] [--agent-config <file>] <user> [--sizes] [--json]
#
# admin status with only <user>'s projects: also after admin remove-user, whose projects and volumes stay until an
# administrator deletes them (admin remove-project). Read-only: no lock, no journal line (server/lib/status.sh).
# Ported from positron-remote src/cli.ts (admin projects).

FNKC_LIB="${FNKC_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)}"
# shellcheck source=server/lib/users.sh
source "$FNKC_LIB/users.sh"

usage='usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin projects [--account <name>] [--agent-config <file>] <user> [--sizes] [--json]'
users_setup "$usage" 'sizes json' "$@"
((${#USERS_ARGS[@]} == 1)) || die "$usage"
check_user "${USERS_ARGS[0]}"
# shellcheck source=server/lib/status.sh
source "$FNKC_LIB/status.sh"
status_show "${USERS_ARGS[0]}"
