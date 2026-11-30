#!/usr/bin/env bash
# install-image <image>: receive the pinned environment image from the client (after start answered image-missing)
# and load it once every byte matches the digest (docs/spec.md «Requests», «install-image stream»; src/agent.ts
# installImage, src/image-store.ts receiveImage). Answers {"installed": true}.
#
# An image already on the host (image_on_host ready) answers at once without reading the stream. Otherwise one upload
# at a time: the image-upload lock, waited for up to an hour with a message on stderr; the image is checked again
# under it, since the upload just finished may have been this one. The stream is read without the host lock, so
# other projects keep starting meanwhile; only docker load takes the image-store lock (image-store.sh).
source "$FNKC_LIB/request.sh"
source "$FNKC_LIB/config.sh"
config_file=''
[[ ! -e "$FNKC_AGENT_CONFIG" ]] || config_file="$FNKC_AGENT_CONFIG"
config_require "$config_file"
source "$FNKC_LIB/images.sh"
source "$FNKC_LIB/image-store.sh"

# How long an upload waits for another one (UPLOAD_QUEUE_MS).
readonly UPLOAD_QUEUE_SECONDS=3600

umask 077
export LC_ALL=C
# A dropped connection or a kill still runs the EXIT trap that removes the staging folder.
trap 'exit 129' HUP
trap 'exit 143' TERM

image="$1"
repository="$(images_repository "$image")"
allowed=0 list=''
for a in "${CFG_ALLOWED_IMAGES[@]}"; do
  [[ "$repository" != "$a" ]] || allowed=1
  list+="${list:+, }$a"
done
((allowed)) || fail "image not allowed on this host: $image (allowed: $list)"

image_on_host "$image"
if [[ "$IMAGE_STATE" == ready ]]; then
  jq -cn '{installed: true}'
  exit 0
fi
container_host

lock_acquire -m 'Waiting for another image upload to this host to finish' image-upload "$UPLOAD_QUEUE_SECONDS"
# The wait can be long: a key removed meanwhile ends the request (agent.ts authorized, again under the lock).
key_file="$FNKC_KEYS_DIR/$FNKC_USER.pub"
[[ -f "$key_file" && -r "$key_file" ]] || fail "no SSH key for user '$FNKC_USER' on this host"
image_on_host "$image"
if [[ "$IMAGE_STATE" != ready ]]; then
  store_receive "$image" "$HOST_ARCH"
fi
jq -cn '{installed: true}'
