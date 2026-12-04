#!/usr/bin/env bash
# sudo /opt/fnkc-ctl-sh/fnkc-ctl admin record-image [--account <name>] [--agent-config <file>] <repository@sha256:...>
#
# Records the image ID of an upload tag that has no record of its upload (<imageStagingDir>/loaded/<digest hex>), so
# that projects and the host tools use it without a new upload (docs/spec.md «Admin commands»; src/image-store.ts
# recordExistingImage, src/cli.ts admin record-image). The digest of such an image cannot be checked any more, so the
# evidence is a project container fnkc-ctl created for it: one pinned to that digest (FNKC_IMAGE_DIGEST), created
# from the upload tag or that image ID, and every project container pinned to the digest runs exactly the image the
# tag names now. Otherwise nothing is recorded and the command exits 1 with the reason; a damaged record or a moved
# tag is never overwritten; a recorded or pulled image needs nothing.
#
# Root (the admin dispatcher checks it); the record is written as the gateway account (--account, default
# fnkcsh), never as root. Under the image-store lock, as uploads record. One journal line, command=admin-record-image.

FNKC_LIB="${FNKC_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)}"
# shellcheck source=server/lib/users.sh
source "$FNKC_LIB/users.sh"

usage="usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin record-image [--account <name>] [--agent-config <file>] <repository@sha256:...>"
users_setup --defer-lock --require-args 1 "$usage" '' "$@"
# shellcheck source=server/lib/images.sh
source "$FNKC_LIB/images.sh"
image="${USERS_ARGS[0]}"
images_check "$image"
users_lock_dir
# Anyone but root or the account itself stops here, before the journal line.
users_as_account true
IMAGES_RUN_AS=(users_as_account)

users_journal record-image
journal_set image "$image"

lock_acquire image-store
images_record_existing "$image"
lock_release image-store

case "$RECORD_STATE" in
  refused)
    users_fail "$RECORD_ERROR"
    ;;
  ready)
    journal_set recorded false id "$IMAGE_ID"
    journal_end ok
    log info "$image needs no record: this host already uses it as $IMAGE_ID"
    ;;
  recorded)
    journal_set recorded true id "$IMAGE_ID"
    journal_end ok
    log info "recorded $image as $IMAGE_ID (the image of $RECORD_CONTAINERS)"
    ;;
  *) die "record-image: unexpected state" ;;
esac
