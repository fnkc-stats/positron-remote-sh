# shellcheck shell=bash
# image-store.sh: receiving an environment image a client uploads, checking every byte against the pinned digest
# before `docker load`, and recording the loaded image ID (docs/spec.md «install-image stream», reference/lifecycle.md
# «Upload and storage bounds»; ported from positron-remote src/image-store.ts receiveImage, PartReader,
# unpackedSize, isLoadedUpload, dockerArchive).
#
#   source "$FNKC_LIB/request.sh"; config_require ...; source "$FNKC_LIB/images.sh"   first
#   source "$FNKC_LIB/image-store.sh"     sources oci.sh and container.sh (memory_bytes, container_host)
#
#   store_receive <image> <x64|arm64>     read the upload from stdin, check it, load it under the image-store lock
#                                         and record it; the caller holds the image-upload lock
#
# Upload format, on stdin: parts, each "<size in bytes>\n" followed by that many bytes, in this order: the manifest or
# index the pinned digest names; for an index, the manifest for the host's architecture; the config, then each
# distinct layer in manifest order. Each part is written to a private folder under imageStagingDir and checked
# against its digest and size before the next is read. Reading data or EOF has a 60 s idle and a 4 h overall
# deadline. Then the config's architecture, and every layer's unpacked size against maxUnpackedImage (decompressed,
# never extracted). Only then, under the image-store lock: the storage budget, `docker load` of a tar of the checked
# blobs that tags the image with its upload tag, and the check that the tag names the checked upload.
#
# Refusals answer through request.sh: image-rejected when the content does not match its digest, size, architecture,
# format or bounds; a plain error for the host's side (staging space, storage budget, a timeout, a stream that ends
# early or goes on). The staging folder is removed in any case (an on_exit handler); remnants of killed uploads are removed
# by the next upload, under the image-upload lock.

[[ -n "${FNKC_IMAGE_STORE_LOADED:-}" ]] && return 0
FNKC_IMAGE_STORE_LOADED=1

# shellcheck source=server/lib/oci.sh
source "$FNKC_LIB/oci.sh"
# shellcheck source=server/lib/container.sh
source "$FNKC_LIB/container.sh"

# Deadlines in seconds: no data or EOF for this long, the whole upload, docker load, the image-store lock.
: "${STORE_IDLE_SECONDS:=60}"
readonly STORE_TOTAL_SECONDS=$((4 * 3600)) STORE_LOAD_SECONDS=$((30 * 60)) STORE_LOCK_SECONDS=$((35 * 60))

_STORE_DIR='' _STORE_PID='' _STORE_DEADLINE=0 _STORE_DONE=0 _STORE_TOTAL=0 _STORE_SHOWN=0

# _store_cleanup: the exit handler (on_exit): stop a reader still running, remove the staging folder.
_store_cleanup() {
  [[ -z "$_STORE_PID" ]] || kill -- "$_STORE_PID" 2>/dev/null || true
  [[ -z "$_STORE_DIR" ]] || rm -rf -- "$_STORE_DIR"
}

_store_reject() {
  fail_code image-rejected "$*"
}

# _store_wait_time: seconds the next read may wait (the idle deadline, less near the overall one), or fail.
_store_wait_time() {
  local left=$((_STORE_DEADLINE - SECONDS))
  ((left > 0)) || fail 'image upload timed out'
  printf '%s\n' "$((left < STORE_IDLE_SECONDS ? left : STORE_IDLE_SECONDS))"
}

# _store_size <max>: the size line of the next part (PartReader.size). bash reads a pipe a byte at a time, so nothing
# after the newline is consumed.
_store_size() {
  local max="$1" line='' wait rc=0
  wait="$(_store_wait_time)"
  IFS= read -r -n 16 -t "$wait" line || rc=$?
  ((rc <= 128)) || fail 'image upload timed out waiting for data or EOF'
  ((rc == 0)) && is_match '[0-9]{1,15}' "$line" 15 || fail 'image upload: malformed or incomplete'
  line=$((10#$line))
  ((line <= max)) || _store_reject "image upload: a part is larger than allowed ($line bytes)"
  STORE_SIZE="$line"
}

# _store_progress <bytes of the current part>: a line at each quarter of the blobs (log.info in receiveImage).
_store_progress() {
  local now=$(((_STORE_DONE + $1) * 4 / (_STORE_TOTAL > 0 ? _STORE_TOTAL : 1)))
  if ((now > _STORE_SHOWN && _STORE_TOTAL > 0)); then
    _STORE_SHOWN=$now
    info "  $((now * 25))%"
  fi
}

# _store_take <size> <file>: exactly <size> bytes of stdin into <file> (PartReader.take). dd stops at the count, so
# the next part stays in the stream; 64K blocks keep the file growing on slow links (a 1M block is written only once
# full, so a link under 1M per idle period looked stalled); it runs in the background while the size of <file> is watched for the idle and
# overall deadlines.
_store_take() {
  local size="$1" file="$2" got=0 last=-1 since=$SECONDS nap=0.01 rc=0
  : >"$file"
  dd bs=64K count="$size" iflag=count_bytes,fullblock "of=$file" status=none <&0 &
  _STORE_PID=$!
  while kill -0 -- "$_STORE_PID" 2>/dev/null; do
    sleep "$nap"
    case "$nap" in
      0.01) nap=0.1 ;;
      *) nap=1 ;;
    esac
    got="$(stat -c %s -- "$file")"
    if ((got != last)); then
      last=$got since=$SECONDS
      _store_progress "$got"
    fi
    if ((SECONDS - since >= STORE_IDLE_SECONDS || SECONDS >= _STORE_DEADLINE)); then
      fail 'image upload timed out waiting for data or EOF'
    fi
  done
  wait "$_STORE_PID" || rc=$?
  _STORE_PID=''
  ((rc == 0)) || fail 'image upload: cannot read the stream'
  got="$(stat -c %s -- "$file")"
  ((got == size)) || fail 'image upload ended early'
  _store_progress "$size"
}

# _store_part <max> <file>: a whole part (its size line and bytes) into <file>.
_store_part() {
  _store_size "$1"
  _store_take "$STORE_SIZE" "$2"
}

# _store_digest <file>: sha256:<hex> of the file.
_store_digest() {
  local sum
  sum="$(sha256sum -- "$1")"
  printf 'sha256:%s\n' "${sum%% *}"
}

# _store_end: the stream must end after the last layer (PartReader.end).
_store_end() {
  local wait rc=0 byte=''
  wait="$(_store_wait_time)"
  IFS= read -r -n 1 -d '' -t "$wait" byte || rc=$?
  ((rc <= 128)) || fail 'image upload timed out waiting for data or EOF'
  ((rc != 0)) && [[ -z "$byte" ]] || fail 'image upload: unexpected data after the last layer'
}

# _store_unpacked <file> <tar|gzip> <budget>: the layer's decompressed size, rejected above <budget>
# (unpackedSize). gzip reads it as a stream; nothing is extracted.
_store_unpacked() {
  local file="$1" kind="$2" budget="$3" n
  local -
  set +o pipefail
  if [[ "$kind" == gzip ]]; then
    gzip -dc -- "$file" 2>/dev/null | head -c "$((budget + 1))" | wc -c >"$_STORE_DIR/unpacked"
    local -a st=("${PIPESTATUS[@]}")
    n="$(<"$_STORE_DIR/unpacked")"
    n="${n//[[:space:]]/}"
    ((n <= budget)) || _store_reject 'image exceeds unpacked storage budget'
    ((st[0] == 0)) || _store_reject 'image upload: a layer is not valid gzip'
  else
    n="$(stat -c %s -- "$file")"
    ((n <= budget)) || _store_reject 'image exceeds unpacked storage budget'
  fi
  STORE_UNPACKED="$n"
}

# _store_staging_free: bytes available to this account in the staging folder.
_store_staging_free() {
  local out
  out="$(df -B1 --output=avail -- "$CFG_IMAGE_STAGING_DIR")"
  out="${out##*$'\n'}"
  out="${out//[[:space:]]/}"
  is_uint "$out" || die "cannot read the free space of $CFG_IMAGE_STAGING_DIR"
  printf '%s\n' "$out"
}

# _store_is_loaded_upload <inspect object> <config file> <config digest>: isLoadedUpload. On the classic image store
# the image ID is the config's digest. On the containerd store the ID is the digest of a manifest Docker wrote during
# the load, so there the uncompressed layers must be the config's diff IDs and every run setting Docker shows the
# checked config's: the same layers under another config are another image. Absent, null, false, "" and empty lists
# or maps count as the same; objects compare regardless of key order, lists in order.
_store_is_loaded_upload() {
  local img="$1" config="$2" digest="$3" id
  id="$(jq -r '.Id | strings' <<<"$img")"
  [[ "$id" != "$digest" ]] || return 0
  docker_capture -- info --format '{{json .DriverStatus}}'
  ((DOCKER_STATUS == 0)) && [[ "$DOCKER_OUT" == *io.containerd.snapshotter* ]] || return 1
  # shellcheck disable=SC2016 # a jq program, not shell
  jq -e --slurpfile cfg "$config" '
    def blank: . == null or . == false or . == "" or ((type == "array" or type == "object") and length == 0);
    def norm: if blank then null else . end;
    ["User", "ExposedPorts", "Env", "Entrypoint", "Cmd", "Volumes", "WorkingDir", "Labels", "StopSignal",
     "ArgsEscaped", "Healthcheck", "OnBuild", "Shell"] as $fields
    | ($cfg[0] | objects) as $c
    | ($c.rootfs.diff_ids // null) as $ids
    | (.Config // {}) as $shown | ($c.config // {}) as $want
    | ($ids | type) == "array" and ($ids | length) > 0
      and all($ids[]; type == "string" and test("\\Asha256:[0-9a-f]{64}\\z"))
      and (.RootFS.Layers // []) == $ids
      and ($shown | type) == "object" and ($want | type) == "object"
      and all($fields[]; . as $f | ($shown[$f] | norm) == ($want[$f] | norm))' <<<"$img" >/dev/null 2>&1
}

# _store_load <image> <dockerArch> <unpacked bytes>: under the image-store lock (receiveImage's locked()).
_store_load() {
  local image="$1" arch="$2" unpacked="$3" tag stored img id why
  # Our own tag (fnkcsh.local/...): positron-remote's shared <repository>:sha256-<hex> is never untagged or moved.
  tag="$(images_uploaded_tag "$image")"
  image_on_host "$image"
  [[ "$IMAGE_STATE" != ready ]] || return 0 # another upload of the same image finished first
  if [[ "$IMAGE_STATE" != absent ]]; then
    # Never trusted, never run: the checked upload is loaded under the tag again and recorded. The untag fails while
    # a container uses that image; docker load then moves the tag itself, leaving the old image untagged.
    case "$IMAGE_STATE" in
      moved) why="not the image $IMAGE_RECORDED that was uploaded" ;;
      invalid) why='with a damaged record of its upload' ;;
      *) why='with no record of its upload' ;;
    esac
    warn "$tag names $IMAGE_ID, $why; loading the checked upload again"
    docker_capture -- image rm --no-prune -- "$tag"
  fi
  stored="$(images_all_json | jq '[.[] | (.Size | numbers) // 0] | add // 0 | floor')"
  is_uint "$stored" || die "cannot add up the image sizes on this host"
  ((stored + unpacked <= STORE_MAX_STORED)) ||
    fail 'host image storage budget exhausted; remove unused images or raise the approved budget'

  local -a layers=()
  local l
  for l in "${OCI_LAYERS[@]}"; do layers+=("blobs/sha256/${l:7:64}"); done
  jq -cn --arg c "blobs/sha256/${OCI_CONFIG#sha256:}" --arg t "$tag" \
    '[{Config: $c, RepoTags: [$t], Layers: $ARGS.positional}]' --args "${layers[@]}" >"$_STORE_DIR/archive/manifest.json"
  # The archive holds only manifest.json and blobs/sha256/<hex> of the checked blobs: names built here from digests
  # that passed sha256:<64 hex>, never taken from the upload.
  docker_capture -t "$STORE_LOAD_SECONDS" -- load -q < <(tar -C "$_STORE_DIR/archive" -cf - --owner=0 --group=0 \
    --numeric-owner -- manifest.json blobs)
  local tar_pid=$! tar_rc=0
  wait "$tar_pid" || tar_rc=$?
  ((DOCKER_STATUS == 0)) || refuse "docker load: $(_docker_why)"
  ((tar_rc == 0)) || die "cannot write the image archive for docker load (tar status $tar_rc)"

  img="$(image_inspect "$tag")"
  if [[ -z "$img" || "$(jq -r '.Architecture | strings' <<<"$img")" != "$arch" ]]; then
    docker_capture -- image rm -- "$tag"
    fail 'image upload: the loaded image is not usable on this host'
  fi
  id="$(jq -r '.Id | strings' <<<"$img")"
  is_match "$IMAGES_ID_RE" "$id" 71 || fail "image upload: unexpected image ID ${id:0:80}"
  # Only the checked upload is recorded: a tag moved between the load and this inspection is not.
  _store_is_loaded_upload "$img" "$_STORE_DIR/archive/blobs/sha256/${OCI_CONFIG#sha256:}" "$OCI_CONFIG" ||
    fail "image upload: $tag names $id after the load, not the checked upload; not recorded, so projects do not use it"
  images_record_loaded "$image" "$id"
}

store_receive() {
  local image="$1" arch="$2" digest want top manifest blob d size kind unpacked=0 entry
  digest="${image##*@}"
  case "$arch" in
    x64) want=amd64 ;;
    arm64) want=arm64 ;;
    *) die "store_receive: arch must be x64 or arm64" ;;
  esac
  local reserve max_unpacked
  reserve="$(memory_bytes "$CFG_IMAGE_RESERVE")"
  max_unpacked="$(memory_bytes "$CFG_MAX_UNPACKED_IMAGE")"
  STORE_MAX_STORED="$(memory_bytes "$CFG_MAX_IMAGE_STORAGE")"

  mkdir -p -- "${CFG_IMAGE_STAGING_DIR%/*}"
  [[ -d "$CFG_IMAGE_STAGING_DIR" ]] || mkdir -m 700 -- "$CFG_IMAGE_STAGING_DIR" 2>/dev/null ||
    [[ -d "$CFG_IMAGE_STAGING_DIR" ]] || die "cannot create $CFG_IMAGE_STAGING_DIR"
  # The caller holds the image-upload lock: these can only be remnants of interrupted uploads.
  for entry in "$CFG_IMAGE_STAGING_DIR"/upload-*; do
    [[ "${entry##*/}" =~ ^upload-[A-Za-z0-9]+$ ]] || continue
    rm -rf -- "$entry"
  done
  on_exit _store_cleanup
  _STORE_DIR="$(mktemp -d -- "$CFG_IMAGE_STAGING_DIR/upload-XXXXXXXXXX")"
  mkdir -p -- "$_STORE_DIR/archive/blobs/sha256"
  _STORE_DEADLINE=$((SECONDS + STORE_TOTAL_SECONDS))

  top="$_STORE_DIR/top.json"
  _store_part "$OCI_MAX_MANIFEST" "$top"
  [[ "$(_store_digest "$top")" == "$digest" ]] ||
    _store_reject 'image upload: the manifest does not match the pinned digest'
  manifest="$top"
  oci_kind "$top"
  [[ -z "$OCI_ERROR" ]] || _store_reject "$OCI_ERROR"
  if [[ "$OCI_KIND" == index ]]; then
    oci_platform "$top" "$arch"
    [[ -z "$OCI_ERROR" ]] || _store_reject "$OCI_ERROR"
    d="$OCI_DIGEST"
    manifest="$_STORE_DIR/platform.json"
    _store_part "$OCI_MAX_MANIFEST" "$manifest"
    [[ "$(_store_digest "$manifest")" == "$d" ]] ||
      _store_reject "image upload: the $want manifest does not match the index"
  fi
  oci_manifest "$manifest"
  [[ -z "$OCI_ERROR" ]] || _store_reject "$OCI_ERROR"

  local free
  free="$(_store_staging_free)"
  ((OCI_TOTAL + reserve <= free)) || fail 'insufficient image staging space (including reserve)'
  _STORE_TOTAL=$OCI_TOTAL _STORE_DONE=0 _STORE_SHOWN=0
  info "Receiving environment image $image ($(((OCI_TOTAL + 500000) / 1000000)) MB)"
  for blob in "${OCI_BLOBS[@]}"; do
    read -r d size kind <<<"$blob"
    _store_size "$OCI_MAX_IMAGE"
    ((STORE_SIZE == size)) || _store_reject "image upload: $d has the wrong size"
    _store_take "$size" "$_STORE_DIR/archive/blobs/sha256/${d#sha256:}"
    [[ "$(_store_digest "$_STORE_DIR/archive/blobs/sha256/${d#sha256:}")" == "$d" ]] ||
      _store_reject "image upload: $d does not match its content"
    _STORE_DONE=$((_STORE_DONE + size))
  done
  _store_end

  oci_config_arch "$_STORE_DIR/archive/blobs/sha256/${OCI_CONFIG#sha256:}"
  [[ -z "$OCI_ERROR" ]] || _store_reject "$OCI_ERROR"
  [[ "$OCI_ARCH" == "$want" ]] || _store_reject "image upload: the image is for $OCI_ARCH, this host is $want"
  for blob in "${OCI_LAYERS[@]}"; do
    read -r d kind <<<"$blob"
    _store_unpacked "$_STORE_DIR/archive/blobs/sha256/${d#sha256:}" "$kind" "$((max_unpacked - unpacked))"
    unpacked=$((unpacked + STORE_UNPACKED))
  done

  lock_acquire image-store "$STORE_LOCK_SECONDS"
  _store_load "$image" "$want" "$unpacked"
  lock_release image-store
  info 'Environment image is ready on this host'
}
