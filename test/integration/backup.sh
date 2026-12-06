#!/usr/bin/env bash
# Linux CI fixture for the actual volume-backup.sh entry point, Docker and restic.
# Only generated data and a disposable local repository are used. Run as a non-root account with Docker access.
set -euo pipefail
shopt -s inherit_errexit
umask 077

REPO="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=test/helpers/versions.bash
source "$REPO/test/helpers/versions.bash"
# Same restic pin as the original backup integration fixture.
RESTIC_IMAGE=restic/restic@sha256:136600b6ff6843d61d355f7f71f460a166429f35de6fd11b568fece3c9a4d510
image="ubuntu@${TEST_UBUNTU_IMAGE##*@}"

step() { printf '\n==> %s\n' "$*"; }
fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}
expect_refusal() {
  local reason="$1" out
  shift
  if out="$("$@" 2>&1)"; then
    fail "expected refusal containing '$reason', got success: $out"
  fi
  [[ "$out" == *"$reason"* ]] || fail "expected refusal containing '$reason', got: $out"
}

((EUID != 0)) || fail 'run the fixture as the non-root Linux CI account with Docker access'
account="$(id -un)"
work="$(mktemp -d -- /tmp/fnkcsh-backup-it.XXXXXXXXXX)"
restic_container='' source_volume='' restored='' retry='' refused='' failed_build='' failed_tag=''
cleanup() {
  local volume tag
  [[ -z "$restic_container" ]] || docker rm -- "$restic_container" >/dev/null 2>&1 || true
  for volume in "$source_volume" "$restored" "$retry" "$refused"; do
    [[ -z "$volume" ]] || docker volume rm -- "$volume" >/dev/null 2>&1 || true
  done
  for tag in "$failed_tag" "$failed_build"; do
    [[ -z "$tag" ]] || docker image rm -- "$tag" >/dev/null 2>&1 || true
  done
  rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Use distinct Docker names for each invocation.
digest="$(printf '%s' "$work" | sha256sum)"
digest="${digest%% *}"
[[ "$digest" =~ ^[a-f0-9]{64}$ ]] || fail 'could not generate fixture names'
project="backup-${digest:0:16}"
source_volume="fnkcsh-ci-$project-project"
restored="fnkcsh.restore.$project"
retry="$restored-retry"
refused="$restored-refused"
archive="/$source_volume.tar"
config="$work/agent.json"
staging="$work/images"
failed_image="${image%%@*}@sha256:$digest"

step 'prepare pinned tools and an isolated backup configuration'
docker pull -- "$RESTIC_IMAGE" >/dev/null
docker pull -- "$image" >/dev/null
mkdir -p -- "$work/bin" "$staging/loaded" "$work/build"
container_id="$(docker create -- "$RESTIC_IMAGE")"
[[ "$container_id" =~ ^[a-f0-9]{64}$ ]] || fail 'unexpected restic container ID'
restic_container="$container_id"
docker cp -- "$restic_container:/usr/bin/restic" "$work/bin/restic"
docker rm -- "$restic_container" >/dev/null
restic_container=''
chmod 700 -- "$work/bin/restic"
# Pass only the fixture's restic settings. In particular, discard any caller-supplied password or repository.
fixture_env=(env -i "PATH=$work/bin:/usr/sbin:/usr/bin:/sbin:/bin" "HOME=$HOME"
  "RESTIC_REPOSITORY=$work/restic" "RESTIC_CACHE_DIR=$work/cache" RESTIC_PASSWORD=disposable-backup-fixture)
restic() { "${fixture_env[@]}" "$work/bin/restic" "$@"; }
backup=("${fixture_env[@]}" "$REPO/server/volume-backup.sh" --account "$account" --agent-config "$config")

jq -n --arg repo "${image%%@*}" --arg staging "$staging" --arg lock "$work/locks" \
  '{allowedImages: [$repo], imageStagingDir: $staging, lockDir: $lock, requireProvenance: false}' >"$config"
restic init

step 'seed an owned project volume with a hard link, restricted modes and set-ID bits'
docker volume create -- "$source_volume" >/dev/null
docker run --rm --pull never --network none --user 0:0 \
  --mount "type=volume,source=$source_volume,target=/data" --entrypoint sh -- "$image" -eu -c '
    printf "%s\n" private-backup-fixture >/data/result.txt
    mkdir /data/sub /data/sgid
    printf "%s\n" shared >/data/sub/f
    ln /data/sub/f /data/sub/g
    touch /data/suid
    chown -R 1000:1000 /data/result.txt /data/sub /data/suid /data/sgid
    chmod 600 /data/result.txt
    chmod 400 /data/sub/f
    chmod 500 /data/sub
    chmod 4755 /data/suid
    chmod 2755 /data/sgid
    test -u /data/suid
    test -g /data/sgid
  '

step 'a Docker producer that writes a partial stream and exits nonzero saves no snapshot'
# Replace only the tar binary in this test image. Both the Docker CLI and the restic subprocess are real.
cat >"$work/build/Dockerfile" <<'DOCKERFILE'
ARG BASE_IMAGE
FROM ${BASE_IMAGE}
COPY --chmod=755 tar /usr/local/bin/tar
DOCKERFILE
cat >"$work/build/tar" <<'TAR'
#!/bin/sh
printf '%s' partial-fixture-archive
printf '%s\n' fixture-producer-failed >&2
exit 17
TAR
failed_build="fnkc-backup-fixture.invalid/helper:$project"
docker build --network none --pull=false --build-arg "BASE_IMAGE=$image" -t "$failed_build" -- "$work/build"
# Reuse the resolver's tag and record paths so the fixture follows the on-host format.
FNKC_LIB="$REPO/server/lib"
# shellcheck source=server/lib/config.sh
source "$FNKC_LIB/config.sh"
config_require "$config"
# shellcheck source=server/lib/images.sh
source "$FNKC_LIB/images.sh"
failed_tag="$(images_uploaded_tag "$failed_image")"
record="$(images_loaded_record "$failed_image")"
failed_id="$(docker image inspect --format '{{.Id}}' -- "$failed_build")"
[[ "$failed_id" =~ ^sha256:[a-f0-9]{64}$ ]] || fail 'unexpected image ID for the failed producer fixture'
docker tag -- "$failed_id" "$failed_tag"
printf '%s\n' "$failed_id" >"$record"
expect_refusal 'fixture-producer-failed' "${backup[@]}" backup "$source_volume" "$failed_image"
restic snapshots --json | jq -e 'length == 0' >/dev/null || fail 'partial snapshot survived'

step 'back up and verify exactly one snapshot'
"${backup[@]}" backup "$source_volume" "$image"
snapshots="$(restic snapshots --json)"
jq -e --arg volume "$source_volume" \
  '(length == 1) and (.[0].tags | sort == (["fnkcsh", $volume] | sort))' \
  <<<"$snapshots" >/dev/null || fail "unexpected snapshots: $snapshots"
snapshot="$(jq -er '.[0].id | select(test("^[a-f0-9]{64}$"))' <<<"$snapshots")"
restic check

step 'restore and check the content, label, ownership, modes and hard links'
"${backup[@]}" restore "$snapshot" "$archive" "$restored" "$image"
label="$(docker volume inspect --format '{{index .Labels "fnkcsh.restore"}}' -- "$restored")"
[[ "$label" == "$snapshot:$archive" ]] || fail "unexpected restore label: $label"
data="$(docker run --rm --pull never --network none --user 1000:1000 \
  --mount "type=volume,source=$restored,target=/data,readonly" --entrypoint cat -- "$image" /data/result.txt)"
[[ "$data" == private-backup-fixture ]] || fail "unexpected restored content: $data"
restored_stat=(docker run --rm --pull never --network none --user 0:0
  --mount "type=volume,source=$restored,target=/data,readonly" --entrypoint stat -- "$image")
modes="$("${restored_stat[@]}" -c '%n %u:%g %a' -- /data/result.txt /data/sub /data/sub/f /data/suid /data/sgid)"
expected_modes=$'/data/result.txt 1000:1000 600\n/data/sub 1000:1000 500\n/data/sub/f 1000:1000 400\n/data/suid 1000:1000 755\n/data/sgid 1000:1000 755'
[[ "$modes" == "$expected_modes" ]] || fail "unexpected restored owners or modes: $modes"
links="$("${restored_stat[@]}" -c '%i %h' -- /data/sub/f /data/sub/g)"
[[ "$links" =~ ^([0-9]+)\ 2$'\n'([0-9]+)\ 2$ && "${BASH_REMATCH[1]}" == "${BASH_REMATCH[2]}" ]] ||
  fail "restored files are not two links to one inode: $links"

step 'an existing target is refused and a failed restore is retryable'
expect_refusal 'Restore target already exists' "${backup[@]}" restore "$snapshot" "$archive" "$restored" "$image"
expect_refusal 'Restore failed' "${backup[@]}" restore "$snapshot" /no-such.tar "$retry" "$image"
expect_refusal 'no such volume' docker volume inspect -- "$retry"
"${backup[@]}" restore "$snapshot" "$archive" "$retry" "$image"
label="$(docker volume inspect --format '{{index .Labels "fnkcsh.restore"}}' -- "$retry")"
[[ "$label" == "$snapshot:$archive" ]] || fail "unexpected retried restore label: $label"

step 'refuse moved, unrecorded and disallowed helper images'
docker tag -- "$image" "$failed_tag"
expect_refusal 'not the image' "${backup[@]}" backup "$source_volume" "$failed_image"
rm -- "$record"
expect_refusal 'no record' "${backup[@]}" restore "$snapshot" "$archive" "$refused" "$failed_image"
expect_refusal 'no such volume' docker volume inspect -- "$refused"
expect_refusal 'not allowed' "${backup[@]}" backup "$source_volume" "example.invalid/fixture@sha256:$digest"
restic snapshots --json | jq -e --arg snapshot "$snapshot" \
  '(length == 1) and (.[0].id == $snapshot)' >/dev/null || fail 'an untrusted image left a snapshot'

printf '\nOK: real restic backup and restore, metadata and link preservation, failure cleanup and helper image refusals\n'
