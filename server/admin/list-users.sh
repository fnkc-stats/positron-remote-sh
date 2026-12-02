#!/usr/bin/env bash
# sudo /opt/fnkc-ctl-sh/fnkc-ctl admin list-users [--account <name>] [--agent-config <file>]
#
# The users with a marked line (fnkc-ctl-sh:<user>) in the account's authorized_keys, one per line.
# Ported from positron-remote src/admin.ts listUsers.

FNKC_LIB="${FNKC_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)}"
# shellcheck source=server/lib/users.sh
source "$FNKC_LIB/users.sh"

users_setup 'usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin list-users [--account <name>] [--agent-config <file>]' '' "$@"
((${#USERS_ARGS[@]} == 0)) || die 'usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin list-users [--account <name>] [--agent-config <file>]'
users_list
