# shellcheck shell=bash
# shellcheck disable=SC2034 # the names are used by the scripts that source this file
# Shared by build-release.sh, verify-release.sh and publish-release.sh: the release's names and checks.
# The asset names are what the extension looks for (extension/src/client/update.ts) and what the admin docs name.

TAG_PREFIX=fnkcsh-projects-v
BUNDLE=fnkc-ctl-sh-server.tar.gz
CLIENT=fnkc
VSIX=fnkcsh-projects.vsix
COMPAT=fnkcsh-projects-compat.json
ASSETS=("$BUNDLE" "$CLIENT" "$VSIX" "$COMPAT")
# The workflow that builds, attests and publishes releases
SIGNER_WORKFLOW=.github/workflows/release.yml
VERSION_RE='^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,8})$'
# What server/install.sh accepts (its FILE_RE) and needs (a subset of its REQUIRED)
FILE_RE='^(server|container)(/[A-Za-z0-9_][A-Za-z0-9._-]*|/\.gitkeep)+$'
REQUIRED=(server/fnkc-ctl server/VERSION server/install.sh server/agent.example.json container/entrypoint.sh)
CAP_RE='^[a-z][a-z0-9]*(-[a-z0-9]+)*-v[0-9]+$'

die() {
  printf '%s: %s\n' "${0##*/}" "$*" >&2
  exit 1
}

# compat_ok <file>: {"protocol": <integer 1..999>, "capabilities": [<unique names>]} and nothing else
compat_ok() {
  jq -e --arg re "$CAP_RE" '
    type == "object" and (keys == ["capabilities", "protocol"])
    and (.protocol | type == "number" and . == floor and . >= 1 and . < 1000)
    and (.capabilities | type == "array" and length > 0 and length == (unique | length)
         and all(.[]; type == "string" and test($re)))' -- "$1" >/dev/null 2>&1
}

# is_zip <file>: starts like a zip archive (a .vsix is one)
is_zip() { [[ "$(head -c 2 -- "$1")" == PK ]]; }
