#!/usr/bin/env bats
# shellcheck disable=SC2154 # stderr is set by bats run --separate-stderr
# server/requests/install-image.sh, server/lib/image-store.sh and server/lib/oci.sh with the fake docker and a real
# (small) image built here: every manifest and layer checked against its digest and size, the architecture, the
# bounds, the docker load archive, records on the classic and containerd stores, and failures that must surface.

bats_require_minimum_version 1.5.0

setup() {
  load '../helpers/common'
  load '../helpers/gateway'
  setup_gateway getent
  export FNKC_LOG=stderr
  STAGING="$BATS_TEST_TMPDIR/staging"
  set_config --arg d "$BATS_TEST_TMPDIR/locks" --arg s "$STAGING" \
    '.lockDir = $d | .imageStagingDir = $s | .requireProvenance = false | .imageReserve = "1k"'
  fake_reply -o "fnkcsh:x:$(id -u):$(id -g)::$BATS_TEST_TMPDIR/home:/usr/sbin/nologin" -- getent passwd -- fnkcsh
  REPO=ghcr.io/fnkc-stats/r-env
  # docker image inspect -- <ref>: from $FAKE_DIR/objects/<ref with "/" as "_">, else "No such object".
  mkdir -p -- "$FAKE_DIR/objects" "$FAKE_DIR/after-load"
  write_run "$(fake_dir docker image inspect)" <<'EOF'
f="$FAKE_DIR/objects/${4//\//_}"
if [[ -f "$f" ]]; then jq -cs . "$f"; else echo "Error: No such object: $4" >&2; echo '[]'; exit 1; fi
EOF
  load_script
  # docker info: the host (x86_64) and the image store (classic unless $FAKE_DIR/containerd exists).
  write_run "$(fake_dir docker info)" <<'EOF'
case "$3" in
  *Architecture*) echo 'x86_64 4 8589934592' ;;
  *DriverStatus*) if [[ -e "$FAKE_DIR/containerd" ]]; then echo '[["driver-type","io.containerd.snapshotter.v1"]]'; else echo '[["Backing Filesystem","extfs"]]'; fi ;;
esac
EOF
  fake_reply -o '' -- docker image ls
  fake_reply -- docker image rm
  build_image amd64
}

# load_script: docker load keeps the archive, then the images in after-load/ appear.
load_script() {
  write_run "$(fake_dir docker load)" <<'EOF'
cat >"$FAKE_DIR/load.tar"
cp -- "$FAKE_DIR"/after-load/* "$FAKE_DIR/objects/" 2>/dev/null || true
EOF
}

write_run() {
  {
    printf '#!/usr/bin/env bash\n'
    cat
  } >"$1/run"
  chmod +x -- "$1/run"
}

set_config() {
  jq "$@" "$GW_CONFIG" >"$GW_CONFIG.new" && mv -- "$GW_CONFIG.new" "$GW_CONFIG"
}

sha() {
  local s
  s="$(sha256sum -- "$1")"
  printf 'sha256:%s\n' "${s%% *}"
}

# build_image <config arch>: W holds layer.tgz, config.json, manifest.json; sets LAYER, DIFF, CONFIG, MANIFEST,
# IMAGE (pinned to the manifest), TAG, RECORD.
build_image() {
  W="$BATS_TEST_TMPDIR/img"
  mkdir -p -- "$W/root"
  head -c "${DATA_BYTES:-4096}" /dev/urandom >"$W/root/data"
  tar -C "$W/root" -cf "$W/layer.tar" data
  gzip -n -c -- "$W/layer.tar" >"$W/layer.tgz"
  DIFF="$(sha "$W/layer.tar")" LAYER="$(sha "$W/layer.tgz")"
  jq -cn --arg a "$1" --arg d "$DIFF" '{architecture: $a, os: "linux",
    config: {Env: ["PATH=/usr/bin"], Cmd: ["bash"], Labels: {a: "1", b: "2"}}, rootfs: {type: "layers", diff_ids: [$d]}}' \
    >"$W/config.json"
  CONFIG="$(sha "$W/config.json")"
  write_manifest
}

# write_manifest [jq filter]: manifest.json from the blobs, changed by the filter; IMAGE pins it.
write_manifest() {
  jq -cn --arg c "$CONFIG" --argjson cs "$(wc -c <"$W/config.json")" --arg l "$LAYER" \
    --argjson ls "$(wc -c <"$W/layer.tgz")" '{schemaVersion: 2, mediaType: "application/vnd.oci.image.manifest.v1+json",
      config: {mediaType: "application/vnd.oci.image.config.v1+json", digest: $c, size: $cs},
      layers: [{mediaType: "application/vnd.oci.image.layer.v1.tar+gzip", digest: $l, size: $ls}]}' |
    jq -c "${1:-.}" >"$W/manifest.json"
  MANIFEST="$(sha "$W/manifest.json")"
  pin "$MANIFEST"
}

pin() {
  IMAGE="$REPO@$1" TAG="fnkcsh.local/$REPO:sha256-${1#sha256:}" RECORD="$STAGING/loaded/${1#sha256:}"
}

# write_index <arch...>: index.json listing manifest.json for each arch; IMAGE pins it.
write_index() {
  local a list='[]'
  for a in "$@"; do
    list="$(jq -c --arg a "$a" --arg d "$MANIFEST" --argjson s "$(wc -c <"$W/manifest.json")" \
      '. + [{mediaType: "application/vnd.oci.image.manifest.v1+json", digest: $d, size: $s,
        platform: {os: "linux", architecture: $a}}]' <<<"$list")"
  done
  jq -cn --argjson m "$list" '{schemaVersion: 2, mediaType: "application/vnd.oci.image.index.v1+json", manifests: $m}' \
    >"$W/index.json"
  pin "$(sha "$W/index.json")"
}

# stream <file...>: the upload format, each file as "<size>\n<bytes>".
stream() {
  local f
  for f in "$@"; do
    printf '%s\n' "$(wc -c <"$f" | tr -d ' ')"
    cat -- "$f"
  done
}

# loads_as <id> [jq filter]: what docker image inspect shows for the tag after docker load.
loads_as() {
  jq -cn --arg id "$1" --arg t "$TAG" --arg d "$DIFF" '{Id: $id, RepoTags: [$t], RepoDigests: [], Architecture: "amd64",
    Size: 100, RootFS: {Type: "layers", Layers: [$d]},
    Config: {Env: ["PATH=/usr/bin"], Cmd: ["bash"], Labels: {b: "2", a: "1"}, User: "", Volumes: null}}' |
    jq -c "${2:-.}" >"$FAKE_DIR/after-load/${TAG//\//_}"
}

# upload <stream file>: install-image $IMAGE with the file on stdin through a pipe, as ssh gives it.
upload() {
  run --separate-stderr gateway "agent install-image $IMAGE" < <(cat -- "$1")
}

assert_rejected() {
  assert_status 1
  [[ "$(reply_field .code)" == '"image-rejected"' ]]
  assert_reply_error "$1"
  refute_called_load
}

assert_reply_error() {
  [[ "$(jq -r .error <<<"$output")" == *"$1"* ]] || {
    printf 'expected error containing: %s\nreply: %s\nstderr: %s\n' "$1" "$output" "$stderr" >&2
    return 1
  }
}

refute_called_load() {
  refute grep -qE '^docker load( |$)' "$FAKE_DIR/calls.log"
  refute compgen -G "$STAGING/upload-*"
}

ID_X="sha256:$(printf 'e%.0s' {1..64})"

@test "install-image: a single-architecture image is checked, loaded under its upload tag and recorded" {
  mkdir -p -- "$STAGING/upload-Old1" && touch "$STAGING/upload-Old1/x"
  stream "$W/manifest.json" "$W/config.json" "$W/layer.tgz" >"$W/s"
  loads_as "$CONFIG"
  upload "$W/s"
  assert_status 0
  [[ "$(reply_field .result)" == '{"installed":true}' ]]
  [[ "$(<"$RECORD")" == "$CONFIG" ]]
  [[ "$stderr" == *"Receiving environment image $IMAGE"* && "$stderr" == *'100%'* ]]
  # The archive: only manifest.json and the checked blobs under names built from their digests.
  [[ "$(tar -tf "$FAKE_DIR/load.tar" | sort)" == "$(printf '%s\n' blobs/ blobs/sha256/ manifest.json \
    "blobs/sha256/${CONFIG#sha256:}" "blobs/sha256/${LAYER#sha256:}" | sort)" ]]
  [[ "$(tar -xOf "$FAKE_DIR/load.tar" manifest.json)" == "[{\"Config\":\"blobs/sha256/${CONFIG#sha256:}\",\"RepoTags\":[\"$TAG\"],\"Layers\":[\"blobs/sha256/${LAYER#sha256:}\"]}]" ]]
  cmp -- <(tar -xOf "$FAKE_DIR/load.tar" "blobs/sha256/${LAYER#sha256:}") "$W/layer.tgz"
  # Remnants of a killed upload and this upload's own folder are gone.
  refute compgen -G "$STAGING/upload-*"
}

@test "install-image: the client's own stream (uploadStream, test/fixtures/upload) installs" {
  # extension/test/upload-stream.test.ts checks that uploadStream writes exactly this file.
  local f="$BATS_TEST_DIRNAME/../fixtures/upload" layer_tar
  CONFIG="$(sha "$f/config.json")" LAYER="$(sha "$f/layer.tgz")"
  layer_tar="$BATS_TEST_TMPDIR/fixture-layer.tar"
  gzip -dc -- "$f/layer.tgz" >"$layer_tar"
  DIFF="$(sha "$layer_tar")"
  pin "$(sha "$f/index.json")"
  loads_as "$CONFIG"
  upload "$f/upload.stream"
  assert_status 0
  [[ "$(reply_field .result)" == '{"installed":true}' ]]
  [[ "$(<"$RECORD")" == "$CONFIG" ]]
  [[ "$(tar -xOf "$FAKE_DIR/load.tar" manifest.json)" == "[{\"Config\":\"blobs/sha256/${CONFIG#sha256:}\",\"RepoTags\":[\"$TAG\"],\"Layers\":[\"blobs/sha256/${LAYER#sha256:}\"]}]" ]]
  cmp -- <(tar -xOf "$FAKE_DIR/load.tar" "blobs/sha256/${LAYER#sha256:}") "$f/layer.tgz"
  refute compgen -G "$STAGING/upload-*"
}

@test "install-image: from an index, the host's architecture is chosen" {
  write_index arm64 amd64
  stream "$W/index.json" "$W/manifest.json" "$W/config.json" "$W/layer.tgz" >"$W/s"
  loads_as "$CONFIG"
  upload "$W/s"
  assert_status 0
  [[ "$(<"$RECORD")" == "$CONFIG" ]]
}

@test "install-image: an image already on the host answers at once, without reading the stream" {
  printf '%s\n' "$(jq -cn --arg p "$IMAGE" '{Id: "'"$ID_X"'", RepoDigests: [$p]}')" >"$FAKE_DIR/objects/${IMAGE//\//_}"
  upload /dev/null
  assert_status 0
  [[ "$(reply_field .result)" == '{"installed":true}' ]]
  refute_called_load
}

@test "install-image: a repository not in allowedImages is refused before any docker call" {
  run --separate-stderr gateway "agent install-image ghcr.io/evil/r-env@$MANIFEST" </dev/null
  assert_status 1
  assert_reply_error "image not allowed on this host: ghcr.io/evil/r-env@$MANIFEST"
  refute_called docker
}

@test "install-image: a tampered manifest, platform manifest or layer is rejected before docker load" {
  cp -- "$W/manifest.json" "$W/m.orig"
  printf ' ' >>"$W/manifest.json"
  stream "$W/manifest.json" "$W/config.json" "$W/layer.tgz" >"$W/s"
  pin "$(sha "$W/m.orig")"
  upload "$W/s"
  assert_rejected 'the manifest does not match the pinned digest'

  cp -- "$W/m.orig" "$W/manifest.json"
  write_index amd64
  {
    cat -- "$W/m.orig"
    printf ' '
  } >"$W/m.bad"
  stream "$W/index.json" "$W/m.bad" "$W/config.json" "$W/layer.tgz" >"$W/s"
  upload "$W/s"
  assert_rejected 'the amd64 manifest does not match the index'

  write_manifest
  # Same size, one byte changed.
  printf 'X' | dd of="$W/layer.tgz" bs=1 seek=20 conv=notrunc status=none
  stream "$W/manifest.json" "$W/config.json" "$W/layer.tgz" >"$W/s"
  upload "$W/s"
  assert_rejected "image upload: $LAYER does not match its content"
}

@test "install-image: a part whose size line differs from its descriptor is rejected" {
  {
    stream "$W/manifest.json" "$W/config.json"
    printf '%s\n' 10
    head -c 10 -- "$W/layer.tgz"
  } >"$W/s"
  upload "$W/s"
  assert_rejected "image upload: $LAYER has the wrong size"
}

@test "install-image: the wrong architecture is rejected (index without it, or config)" {
  write_index arm64
  stream "$W/index.json" "$W/manifest.json" "$W/config.json" "$W/layer.tgz" >"$W/s"
  upload "$W/s"
  assert_rejected 'image has no linux/amd64 version'

  build_image arm64
  stream "$W/manifest.json" "$W/config.json" "$W/layer.tgz" >"$W/s"
  upload "$W/s"
  assert_rejected 'image upload: the image is for arm64, this host is amd64'
}

@test "install-image: oversize manifest, image and unpacked layers are rejected" {
  {
    printf '%s\n' $((4 * 1024 * 1024 + 1))
    cat -- "$W/manifest.json"
  } >"$W/s"
  upload "$W/s"
  assert_rejected 'a part is larger than allowed'

  write_manifest '.layers[0].size = 34359738368'
  stream "$W/manifest.json" >"$W/s"
  upload "$W/s"
  assert_rejected 'image is too large'

  write_manifest
  set_config '.maxUnpackedImage = "4k"'
  stream "$W/manifest.json" "$W/config.json" "$W/layer.tgz" >"$W/s"
  upload "$W/s"
  assert_rejected 'image exceeds unpacked storage budget'
}

@test "install-image: hostile descriptors (traversal, odd types, no layers) are rejected before any blob is read" {
  local f
  for f in '.layers[0].digest = "sha256:../../../../etc/passwd"' '.config.digest = "../x"' \
    '.layers[0].digest = "sha256:'"$(printf 'A%.0s' {1..64})"'"' '.layers[0].size = -1' '.layers[0].size = 1.5' \
    '.layers[0].mediaType = "application/x-evil\n"' '.layers = []' '.mediaType = "text/plain"' '[.]'; do
    : >"$FAKE_DIR/calls.log"
    write_manifest "$f"
    stream "$W/manifest.json" "$W/config.json" "$W/layer.tgz" >"$W/s"
    upload "$W/s"
    assert_status 1
    [[ "$(reply_field .code)" == '"image-rejected"' ]]
    refute_called_load
  done
  refute compgen -G "$BATS_TEST_TMPDIR/etc*"
}

@test "install-image: a truncated stream, or data after the last layer, is an error and loads nothing" {
  stream "$W/manifest.json" "$W/config.json" "$W/layer.tgz" | head -c -5 >"$W/s"
  upload "$W/s"
  assert_status 1
  assert_reply_error 'image upload ended early'
  [[ "$(reply_field .code)" == null ]]
  refute_called_load

  {
    stream "$W/manifest.json" "$W/config.json" "$W/layer.tgz"
    printf 'x'
  } >"$W/s"
  upload "$W/s"
  assert_status 1
  assert_reply_error 'unexpected data after the last layer'
  refute_called_load
}

@test "install-image: a slow but steady upload is not taken for a stall" {
  sed -i 's/^: "${STORE_IDLE_SECONDS:=60}"/STORE_IDLE_SECONDS=3/' "$GW/lib/image-store.sh"
  grep -qx 'STORE_IDLE_SECONDS=3' "$GW/lib/image-store.sh"
  DATA_BYTES=400000 build_image amd64
  stream "$W/manifest.json" "$W/config.json" >"$W/s"
  printf '%s\n' "$(wc -c <"$W/layer.tgz")" >>"$W/s"
  # The layer in 70000-byte pieces, one a second: the whole takes longer than the idle limit, each piece less.
  split -b 70000 -- "$W/layer.tgz" "$W/piece."
  loads_as "$CONFIG"
  run --separate-stderr gateway "agent install-image $IMAGE" < <(
    cat -- "$W/s"
    for p in "$W"/piece.*; do
      cat -- "$p"
      sleep 1
    done
  )
  assert_status 0
  [[ "$(reply_field .result)" == '{"installed":true}' ]]
}

@test "install-image: a stalled stream times out and cleans up" {
  sed -i 's/^: "${STORE_IDLE_SECONDS:=60}"/STORE_IDLE_SECONDS=2/' "$GW/lib/image-store.sh"
  grep -qx 'STORE_IDLE_SECONDS=2' "$GW/lib/image-store.sh"
  stream "$W/manifest.json" "$W/config.json" >"$W/s"
  printf '%s\n' "$(wc -c <"$W/layer.tgz")" >>"$W/s"
  run --separate-stderr gateway "agent install-image $IMAGE" < <(
    cat -- "$W/s"
    sleep 5
  )
  assert_status 1
  assert_reply_error 'timed out waiting for data or EOF'
  refute_called_load
}

@test "install-image: staging space and the storage budget are checked" {
  set_config '.imageReserve = "1000000g"'
  stream "$W/manifest.json" "$W/config.json" "$W/layer.tgz" >"$W/s"
  upload "$W/s"
  assert_status 1
  assert_reply_error 'insufficient image staging space (including reserve)'
  refute_called_load

  set_config '.imageReserve = "1k" | .maxImageStorage = "1m"'
  fake_reply -o "$ID_X" -- docker image ls
  printf '{"Id":"%s","Size":1048000}\n' "$ID_X" >"$FAKE_DIR/objects/$ID_X"
  write_run "$(fake_dir docker image inspect)" <<'EOF'
shift 3
for r in "$@"; do f="$FAKE_DIR/objects/${r//\//_}"; [[ -f "$f" ]] || { echo "Error: No such object: $r" >&2; exit 1; }; done
for r in "$@"; do cat -- "$FAKE_DIR/objects/${r//\//_}"; done | jq -cs .
EOF
  upload "$W/s"
  assert_status 1
  assert_reply_error 'host image storage budget exhausted'
  refute_called_load
}

@test "install-image: docker load failing, a wrong-arch or missing image after it surface and record nothing" {
  stream "$W/manifest.json" "$W/config.json" "$W/layer.tgz" >"$W/s"
  rm -- "$FAKE_DIR/docker/load/run"
  fake_reply -e 'Error: write /var/lib/docker: no space left on device' -s 1 -- docker load
  upload "$W/s"
  assert_status 1
  assert_reply_error 'docker load: docker failed with exit code 1 (details in the server journal)'
  [[ "$output$stderr" != *'no space'* ]]
  [[ ! -e "$RECORD" ]]

  rm -f -- "$FAKE_DIR/docker/load/stderr" "$FAKE_DIR/docker/load/status"
  load_script
  loads_as "$CONFIG" '.Architecture = "arm64"'
  upload "$W/s"
  assert_status 1
  assert_reply_error 'the loaded image is not usable on this host'
  assert_called docker image rm -- "$TAG"
  [[ ! -e "$RECORD" ]]
}

@test "install-image: a tag that names another image after the load is not recorded (classic store)" {
  stream "$W/manifest.json" "$W/config.json" "$W/layer.tgz" >"$W/s"
  loads_as "$ID_X"
  upload "$W/s"
  assert_status 1
  assert_reply_error "image upload: $TAG names $ID_X after the load, not the checked upload"
  [[ ! -e "$RECORD" ]]
}

@test "install-image: on the containerd store, the layers and run settings must be the checked config's" {
  touch "$FAKE_DIR/containerd"
  stream "$W/manifest.json" "$W/config.json" "$W/layer.tgz" >"$W/s"
  loads_as "$ID_X"
  upload "$W/s"
  assert_status 0
  [[ "$(<"$RECORD")" == "$ID_X" ]]

  local f
  for f in '.Config.Env += ["LD_PRELOAD=/x"]' '.Config.Entrypoint = ["/evil"]' '.RootFS.Layers = []' \
    '.RootFS.Layers += ["'"$CONFIG"'"]'; do
    rm -f -- "$RECORD" "$FAKE_DIR/objects/${TAG//\//_}"
    loads_as "$ID_X" "$f"
    upload "$W/s"
    assert_status 1
    assert_reply_error 'not the checked upload'
    [[ ! -e "$RECORD" ]]
  done
}

@test "install-image: an untrusted upload tag is replaced by the checked upload, with a warning" {
  printf '{"Id":"%s","RepoTags":["%s"]}\n' "$ID_X" "$TAG" >"$FAKE_DIR/objects/${TAG//\//_}"
  stream "$W/manifest.json" "$W/config.json" "$W/layer.tgz" >"$W/s"
  loads_as "$CONFIG"
  upload "$W/s"
  assert_status 0
  [[ "$stderr" == *"Warning: $TAG names $ID_X, with no record of its upload; loading the checked upload again"* ]]
  assert_called docker image rm --no-prune -- "$TAG"
  [[ "$(<"$RECORD")" == "$CONFIG" ]]
}

@test "install-image: positron-remote's image under the shared tag is never removed or retagged by an upload" {
  # positron-remote loads uploads under <repository>:sha256-<hex>; on the containerd store its load gets another
  # image ID than ours. Our upload goes under our own tag and leaves that one alone.
  local shared="$REPO:sha256-${IMAGE##*:}"
  printf '{"Id":"%s","RepoTags":["%s"]}\n' "$ID_X" "$shared" >"$FAKE_DIR/objects/${shared//\//_}"
  [[ "$TAG" == "fnkcsh.local/$shared" ]]
  stream "$W/manifest.json" "$W/config.json" "$W/layer.tgz" >"$W/s"
  loads_as "$CONFIG"
  upload "$W/s"
  assert_status 0
  [[ "$(reply_field .result)" == '{"installed":true}' ]]
  [[ "$stderr" != *Warning* ]]
  refute grep -qE '^docker image rm( |$)' "$FAKE_DIR/calls.log"
  refute grep -qF -- " $shared" "$FAKE_DIR/calls.log"
  [[ "$(tar -xOf "$FAKE_DIR/load.tar" manifest.json | jq -c '.[0].RepoTags')" == "[\"$TAG\"]" ]]
  [[ "$(<"$RECORD")" == "$CONFIG" ]]
}

@test "install-image: a second upload waits for the first and says so; a key removed meanwhile ends it" {
  mkdir -m 700 -- "$BATS_TEST_TMPDIR/locks"
  local lock="$BATS_TEST_TMPDIR/locks/image-upload.kernel"
  local reply="$W/reply" report="$W/report" notice='Waiting for another image upload to this host to finish'
  local upload_pid deadline
  stream "$W/manifest.json" "$W/config.json" "$W/layer.tgz" >"$W/s"

  exec 9>>"$lock"
  flock -w 5 9
  gateway "agent install-image $IMAGE" <"$W/s" >"$reply" 2>"$report" 9>&- 3>&- &
  upload_pid=$!
  deadline=$((SECONDS + 15))
  while ! grep -Fq -- "$notice" "$report"; do
    if ((SECONDS >= deadline)) || ! kill -0 "$upload_pid" 2>/dev/null; then
      flock -u 9
      wait "$upload_pid" || true
      cat -- "$report" >&2
      echo "the second upload did not report waiting for the lock" >&2
      return 1
    fi
    sleep 0.05
  done

  rm -- "$GW_KEYS/alice.pub"
  flock -u 9
  exec 9>&-
  status=0
  wait "$upload_pid" || status=$?
  output="$(<"$reply")"
  stderr="$(<"$report")"
  assert_status 1
  assert_reply_error "no SSH key for user 'alice' on this host"
  refute_called_load
}
