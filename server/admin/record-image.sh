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
# shellcheck source=server/lib/image-admin.sh
source "$FNKC_LIB/image-admin.sh"

image_admin_setup "usage: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin record-image [--account <name>] [--agent-config <file>] <repository@sha256:...>" "$@"
image="$IMAGE_ADMIN_IMAGE"
images_check "$image"
# The lock directory belongs to the account: created by root, the gateway could not take its locks.
[[ -d "$FNKC_LOCK_DIR" ]] || image_admin_as_account mkdir -p -m 700 -- "$FNKC_LOCK_DIR" ||
  die "cannot create lock directory $FNKC_LOCK_DIR as $IMAGE_ADMIN_ACCOUNT"
# Anyone but root or the account itself stops here, before the journal line.
image_admin_as_account true

# shellcheck source=server/lib/journal.sh
source "$FNKC_LIB/journal.sh"
if [[ -z "${FNKC_VERSION-}" && -f "$FNKC_LIB/../VERSION" ]]; then
  FNKC_VERSION="$(head -c 64 -- "$FNKC_LIB/../VERSION")"
  is_match '[0-9A-Za-z][0-9A-Za-z.+-]*' "$FNKC_VERSION" 64 || FNKC_VERSION=0.0.0-unknown
fi
journal_dir="$(mktemp -d)" || die "cannot create a temporary directory"
# A die on the way (docker, lock busy, the record) still leaves its journal line.
cleanup() {
  local rc=$?
  [[ -z "${_FNKC_JOURNAL_DIR-}" ]] || journal_end error '' "failed (exit status $rc)"
  rm -rf -- "$journal_dir"
}
trap cleanup EXIT
journal_begin "$journal_dir"
journal_set command admin-record-image by "$(image_admin_by)" image "$image"

lock_acquire image-store
images_record_existing "$image"
lock_release image-store

case "$RECORD_STATE" in
  refused)
    journal_end error '' "$RECORD_ERROR"
    die "$RECORD_ERROR"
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
