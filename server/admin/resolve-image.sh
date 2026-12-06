#!/usr/bin/env bash
# sudo /opt/fnkc-ctl-sh/fnkc-ctl admin resolve-image [--account <name>] [--agent-config <file>] <repository@sha256:...>
#
# Prints the immutable local image ID of an allowed, verified image, for host tools that run it against private
# files (volume-backup.sh, render-reviewed.py): they run only that ID, never a name, which can be moved during
# maintenance. Checks (docs/spec.md «Admin commands»; src/host-image.ts resolveHostImage): the repository is in
# allowedImages; with requireProvenance, the digest passed provenance verification on this host; the local image is
# the one the digest names (pulled: Docker's image for repository@digest; uploaded: the upload tag still names the ID
# recorded when the checked upload was loaded). Anything else exits 1 with the reason. Read-only; use root if the
# upload record is inaccessible. Settings: --agent-config, else /etc/fnkc-ctl-sh/agent.json; defaults under "~"
# are the home of --account (default fnkcsh).

FNKC_LIB="${FNKC_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)}"
# shellcheck source=server/lib/users.sh
source "$FNKC_LIB/users.sh"

usage="usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin resolve-image [--account <name>] [--agent-config <file>] <repository@sha256:...>"
users_setup --defer-lock --require-args 1 "$usage" '' "$@"
# shellcheck source=server/lib/images.sh
source "$FNKC_LIB/images.sh"
images_resolve "${USERS_ARGS[0]}"
