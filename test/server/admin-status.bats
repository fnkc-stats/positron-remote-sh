#!/usr/bin/env bats
# shellcheck disable=SC2154 # output and stderr are set by bats' run
# `admin status` and `admin projects` (server/admin/{status,projects}.sh, server/lib/status.sh) with a fake docker:
# every user's projects (removed users too), host memory, installed releases, restore volumes; spoofed and hostile
# objects never show as projects; docker failures surface; remove-user lists what is left of the user.

bats_require_minimum_version 1.5.0

setup() {
  load '../helpers/common'
  setup_fakes getent logger restic
  fake_reply -o 'restic 0.17.0 compiled with go1.23.1 on linux/amd64' -- restic version
  export FNKC_LOG=stderr
  HOME_DIR="$BATS_TEST_TMPDIR/home"
  CONF="$BATS_TEST_TMPDIR/agent.json"
  FNKC_INSTALL_TEST_ROOT="$BATS_TEST_TMPDIR/root"
  mkdir -p -- "$HOME_DIR/.ssh" "$FAKE_DIR"/obj/{container,volume,image} "$FNKC_INSTALL_TEST_ROOT"
  jq -n --arg k "$BATS_TEST_TMPDIR/keys" --arg l "$BATS_TEST_TMPDIR/locks" --arg s "$BATS_TEST_TMPDIR/staging" \
    '{keysDir: $k, lockDir: $l, imageStagingDir: $s, allowedImages: ["ghcr.io/fnkc-stats/r-env"], reserveMemory: "2g"}' \
    >"$CONF"
  fake_reply -o "fnkcsh:x:$(id -u):$(id -g)::$HOME_DIR:/usr/sbin/nologin" -- getent passwd -- fnkcsh
  fake_reply -- logger
  printf 'command="x",restrict ssh-ed25519 AAAA fnkc-ctl-sh:alice\n' >"$HOME_DIR/.ssh/authorized_keys"
  export HOME_DIR CONF FNKC_INSTALL_TEST_ROOT
  fake_docker
}

admin() {
  local sub="$1"
  shift
  bash "$REPO_ROOT/server/admin/$sub.sh" --account fnkcsh --agent-config "$CONF" "$@"
}

# The fake docker: objects in $FAKE_DIR/obj/<kind>/<name> (images by ID). $FAKE_DIR/fail.<word> makes calls whose
# first word (or "volume-inspect", "image-inspect") is <word> fail; $FAKE_DIR/fail.docker makes every call fail.
fake_docker() {
  mkdir -p -- "$FAKE_DIR/docker"
  cat >"$FAKE_DIR/docker/run" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
o="$FAKE_DIR/obj"
fail() { [[ ! -e "$FAKE_DIR/fail.$1" ]] || { echo "Error: $1 broke" >&2; exit 1; }; }
inspect() {
  local kind="$1" n rc=0
  local -a found=()
  shift
  for n in "$@"; do
    if [[ -f "$o/$kind/$n" ]]; then found+=("$o/$kind/$n"); else
      echo "Error: No such object: $n" >&2
      rc=1
    fi
  done
  if ((${#found[@]})); then jq -cs . "${found[@]}"; else echo '[]'; fi
  exit "$rc"
}
fail docker
fail "$1"
case "$1 ${2-}" in
  'ps -aq') ls -- "$o/container"; exit 0 ;;
  'volume ls') ls -- "$o/volume"; exit 0 ;;
  'container inspect') inspect container "${@:4}" ;;
  'volume inspect') fail volume-inspect; inspect volume "${@:4}" ;;
  'image inspect') fail image-inspect; inspect image "${@:4}" ;;
  'info --format') echo '4 8589934592'; exit 0 ;;
  'stats --no-stream') printf 'fnkcsh-alice-a\t1.5GiB / 4GiB\n'; exit 0 ;;
  'system df') cat -- "$FAKE_DIR/df.json"; exit 0 ;;
esac
echo "fake docker: unexpected call: $*" >&2
exit 99
EOF
  chmod +x -- "$FAKE_DIR/docker/run"
}

IMG="sha256:$(printf 'a%.0s' {1..64})"
# container <name> <user> <project> <running> [memory]: a managed container labelled for <user>'s <project>.
container() {
  jq -cn --arg n "/$1" --arg u "$2" --arg p "$3" --argjson r "$4" --argjson m "${5:-0}" --arg img "$IMG" '
    {Name: $n, Image: $img, HostConfig: {Memory: $m},
     State: {Running: $r, Status: (if $r then "running" else "exited" end), StartedAt: "2026-11-30T10:00:05.123456789Z"},
     Config: {Image: "r-env:x", Env: ["FNKC_IMAGE_DIGEST=ghcr.io/fnkc-stats/r-env@sha256:\("b" * 64)"],
       Labels: {"fnkcsh.managed": "1", "fnkcsh.user": $u, "fnkcsh.project": $p}}}' >"$FAKE_DIR/obj/container/$1"
}
volume() { # volume <name> [labels-json] [created]
  jq -cn --arg n "$1" --argjson l "${2:-null}" --arg c "${3:-2026-11-28T09:30:00Z}" \
    '{Name: $n, Labels: $l, CreatedAt: $c}' >"$FAKE_DIR/obj/volume/$1"
}
# The host: alice's running a (4 GiB limit) and her volume-only b; bob (no key) with an exited x; a running
# container of another tool without a memory limit; restore volumes; objects that must not show as projects.
host() {
  container fnkcsh-alice-a alice a true 4294967296
  volume fnkcsh-alice-a-project
  volume fnkcsh-alice-a-data
  volume fnkcsh-ext-alice-a-x64-0123456789ab
  volume fnkcsh-alice-b-project
  container fnkcsh-bob-x bob x false
  volume fnkcsh-bob-x-project
  jq -cn '{Name: "/other", State: {Running: true}, HostConfig: {Memory: 0}, Config: {Labels: {}}}' \
    >"$FAKE_DIR/obj/container/other"
  jq -cn --arg img "$IMG" '{Id: $img, Config: {Labels: {"positron.version": "2026.11.0"}}}' \
    >"$FAKE_DIR/obj/image/$IMG"
  volume fnkcsh.restore.alice-a-project-20261129 '{"fnkcsh.restore": "0123abcd:/data/fnkcsh-alice-a-project"}'
  volume fnkcsh.restore.interrupted
  # Labelled restore under a project's name: a restore volume, never alice's
  volume fnkcsh-alice-c-project '{"fnkcsh.restore": "4567cdef:/x"}'
  # Spoofed: alice's labels under another name; a recovery container; a project label with a newline
  container fnkcsh-alice-zz alice spoof true
  container fnkcsh.recovery.alice.a alice a false
  container fnkcsh-carol-p carol $'p\nq' true
  volume 'other-volume'
}

@test "status: every user's projects, removed users, host memory, restore volumes; spoofed objects left out" {
  host
  run --separate-stderr admin status
  assert_status 0
  [ "$(head -n 2 <<<"$output")" = "Host: 4 CPUs, 8.0 GiB; running projects: 1; memory limits of running containers 28.0 GiB (reserved for the system: 2g); per user: 2 projects, 16g
Users with a key: alice" ]
  assert_output_contains "
alice
  a: running, last start 2026-11-30 10:00 ("
  assert_output_contains " ago), memory 1.5GiB / 4GiB, Positron 2026.11.0
    image ghcr.io/fnkc-stats/r-env@sha256:$(printf 'b%.0s' {1..64})
    volumes: fnkcsh-alice-a-data, fnkcsh-alice-a-project, fnkcsh-ext-alice-a-x64-0123456789ab
  b: no container
    volumes: fnkcsh-alice-b-project

bob (removed: no key; their projects stay until you delete them: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-project)
  x: exited, last start 2026-11-30 10:00 ("
  assert_output_contains "
Restore staging volumes (never connected to a project; inspect read-only, then sudo docker volume rm <name>):
  fnkcsh-alice-c-project: created 2026-11-28 09:30 UTC ("
  assert_output_contains " ago), from 4567cdef:/x
  fnkcsh.restore.alice-a-project-20261129: created 2026-11-28 09:30 UTC ("
  assert_output_contains '  fnkcsh.restore.interrupted: created '
  [[ "$output" != *spoof* && "$output" != *carol* && "$output" != *other-volume* && "$output" != *"  c:"* ]]
  [[ "$output" != *recovery* ]]
}

@test "status --json: the document; projects <user> keeps only that user's projects" {
  host
  run --separate-stderr admin status --json
  assert_status 0
  [ "$(jq -c '[.projects[] | [.user, .project, .state, .removedUser]]' <<<"$output")" = \
    '[["alice","a","running",false],["alice","b","no container",false],["bob","x","exited",true]]' ]
  [ "$(jq -c '.host | [.cpus, .memory, .running, .reserved, .maxProjectsPerUser]' <<<"$output")" = \
    '[4,8589934592,1,30064771072,2]' ]
  [ "$(jq -c '.projects[0] | [.memoryLimit, .positron, .lastStart]' <<<"$output")" = \
    '[4294967296,"2026.11.0","2026-11-30T10:00:05.123456789Z"]' ]
  [ "$(jq -c '.restoreVolumes | map([.name, .source])' <<<"$output")" = \
    '[["fnkcsh-alice-c-project","4567cdef:/x"],["fnkcsh.restore.alice-a-project-20261129","0123abcd:/data/fnkcsh-alice-a-project"],["fnkcsh.restore.interrupted",null]]' ]
  [ "$(jq -c '.users' <<<"$output")" = '["alice"]' ]
  run --separate-stderr admin projects bob --json
  assert_status 0
  [ "$(jq -c '[.projects[] | .project]' <<<"$output")" = '["x"]' ]
  run --separate-stderr admin projects bob
  assert_status 0
  assert_output_contains $'\nbob (removed'
  [[ "$output" != *"  a: "* ]]
  run --separate-stderr admin projects dave
  assert_output_contains 'No projects of dave on this host.'
}

@test "status warns about restic on stderr and keeps the JSON output usable" {
  host
  fake_reply -o 'restic 0.16.4 compiled with go1.22 on linux/amd64' -- restic version
  run --separate-stderr admin status --json
  assert_status 0
  [[ "$stderr" == *"restic 0.17 or newer"*"volume backups"* ]]
  jq -e '.restoreVolumes | length == 3' <<<"$output"

  fake_reply -o 'restic 1.0.0 compiled with go1.23 on linux/amd64' -- restic version
  run --separate-stderr admin status --json
  assert_status 0
  [[ "$stderr" != *"restic"* ]]

  rm -- "$FAKE_BIN/restic"
  if ! command -v restic >/dev/null; then
    run --separate-stderr admin status --json
    assert_status 0
    [[ "$stderr" == *"restic 0.17 or newer"*"volume backups"* ]]
    jq -e '.restoreVolumes | length == 3' <<<"$output"
  fi
}

@test "status --sizes: volume sizes from docker system df, totals per project; its failure surfaces" {
  host
  printf '%s\n' '[{"Name": "fnkcsh-alice-a-project", "Size": "1.5GB"}, {"Name": "fnkcsh-alice-a-data", "Size": "512MB"},
    {"Name": "fnkcsh-ext-alice-a-x64-0123456789ab", "Size": "0B"}, {"Name": "fnkcsh-alice-b-project", "Size": "N/A"},
    {"Name": "fnkcsh.restore.alice-a-project-20261129", "Size": "120kB"}]' >"$FAKE_DIR/df.json"
  run --separate-stderr admin status --sizes
  assert_status 0
  assert_output_contains 'volumes: fnkcsh-alice-a-data (512 MiB), fnkcsh-alice-a-project (1.5 GiB), fnkcsh-ext-alice-a-x64-0123456789ab (0 KiB); 2.0 GiB in all'
  assert_output_contains 'volumes: fnkcsh-alice-b-project'$'\n'
  assert_output_contains 'from 0123abcd:/data/fnkcsh-alice-a-project, 120 KiB'
  assert_called docker system df -v --format '{{json .Volumes}}'
  : >"$FAKE_DIR/fail.system"
  run --separate-stderr admin status --sizes
  assert_status 1
  [[ "$stderr" == *'docker system df: Error: system broke'* ]]
}

@test "status: docker failures surface; a failed docker stats only leaves memory out" {
  host
  for f in docker ps volume-inspect info image-inspect; do
    : >"$FAKE_DIR/fail.$f"
    run --separate-stderr admin status
    rm -f -- "$FAKE_DIR/fail.$f"
    assert_status 1
    [[ -z "$output" && "$stderr" == *broke* ]]
  done
  : >"$FAKE_DIR/fail.stats"
  run --separate-stderr admin status
  assert_status 0
  [[ "$stderr" == *'warning: memory use not shown: Error: stats broke'* ]]
  assert_output_contains '  a: running, last start'
  [[ "$output" != *'memory 1.5GiB'* ]]
}

@test "status: hostile Docker strings are shown without control characters; bad arguments refused before docker" {
  container fnkcsh-alice-a alice a false
  jq '.State.Status = "exit\u001b[31med\nfake line"' "$FAKE_DIR/obj/container/fnkcsh-alice-a" >"$FAKE_DIR/c.json"
  mv -- "$FAKE_DIR/c.json" "$FAKE_DIR/obj/container/fnkcsh-alice-a"
  volume fnkcsh.restore.x '{"fnkcsh.restore": "a\nb"}' $'2026\n'
  run --separate-stderr admin status
  assert_status 0
  assert_output_contains '  a: exit?[31med?fake line'
  assert_output_contains '  fnkcsh.restore.x: created 2026?, from a?b'
  : >"$FAKE_DIR/calls.log"
  for args in 'projects' 'projects Alice' 'projects ../x' 'projects a b' 'status extra' 'status --bogus'; do
    read -ra words <<<"$args"
    run --separate-stderr admin "${words[@]}"
    assert_status 1
  done
  refute_called docker
}

# release <id> [files...]: a release directory with a MANIFEST of its files.
release() {
  local d="$FNKC_INSTALL_TEST_ROOT/opt/fnkc-ctl-sh/releases/$1" f
  shift
  mkdir -p -- "$d/server"
  for f in "$@"; do printf '%s\n' "$f" >"$d/$f"; done
  for f in "$@"; do
    case "$f" in
      server/fnkc-ctl | server/install.sh | server/refresh-trust-root.sh) chmod 0755 -- "$d/$f" ;;
      *) chmod 0644 -- "$d/$f" ;;
    esac
  done
  (cd -- "$d" && sha256sum -- "$@" >MANIFEST)
  chmod 0644 -- "$d/MANIFEST"
}

@test "status: installed releases checked against their MANIFEST; an unfinished switch and no install are shown" {
  local p="$FNKC_INSTALL_TEST_ROOT/opt/fnkc-ctl-sh"
  run --separate-stderr admin status
  assert_status 0
  assert_output_contains "Installed release: none; previous: none
  ! no release installed in $p: run server/install.sh from the server bundle"
  release 0.2.0-aaaaaaaaaaaa server/fnkc-ctl server/VERSION
  release 0.1.0-bbbbbbbbbbbb server/fnkc-ctl server/VERSION server/gone
  printf 'changed\n' >"$p/releases/0.1.0-bbbbbbbbbbbb/server/VERSION"
  rm -- "$p/releases/0.1.0-bbbbbbbbbbbb/server/gone"
  printf 'x\n' >"$p/releases/0.1.0-bbbbbbbbbbbb/server/extra"
  ln -s releases/0.2.0-aaaaaaaaaaaa "$p/current"
  ln -s releases/0.1.0-bbbbbbbbbbbb "$p/previous-release"
  run --separate-stderr admin status
  assert_status 0
  assert_output_contains "Installed release: 0.2.0-aaaaaaaaaaaa (2 files, all match its manifest); previous: 0.1.0-bbbbbbbbbbbb (3 files, 3 problems)
  ! previous release: server/VERSION: changed (install.sh --rollback refuses it)
  ! previous release: server/gone: missing (install.sh --rollback refuses it)
  ! previous release: server/extra: not in its MANIFEST (install.sh --rollback refuses it)"
  [[ "$output" != *'! active'* && "$output" != *'unfinished'* ]]
  printf '%s\n' releases/0.1.0-bbbbbbbbbbbb releases/0.2.0-aaaaaaaaaaaa releases/0.2.0-aaaaaaaaaaaa \
    releases/0.1.0-bbbbbbbbbbbb >"$p/.release-switch"
  ln -sfn /etc "$p/previous-release"
  run --separate-stderr admin status --json
  assert_status 0
  [ "$(jq -c '.release | [.active.id, .previous, .pendingSwitch.current, .pendingSwitch.fromPrevious, .problems]' <<<"$output")" = \
    '["0.2.0-aaaaaaaaaaaa",null,"0.1.0-bbbbbbbbbbbb","0.1.0-bbbbbbbbbbbb",["previous-release points to /etc, not to a release"]]' ]
  run --separate-stderr admin status
  assert_output_contains '  ! unfinished release switch (.release-switch): to 0.1.0-bbbbbbbbbbbb (previous 0.2.0-aaaaaaaaaaaa), from 0.2.0-aaaaaaaaaaaa (previous 0.1.0-bbbbbbbbbbbb); an install.sh is running'
}

@test "status: mode changes are reported even when the MANIFEST checksums match" {
  local p="$FNKC_INSTALL_TEST_ROOT/opt/fnkc-ctl-sh" active previous
  active="$p/releases/0.2.0-aaaaaaaaaaaa"
  previous="$p/releases/0.1.0-bbbbbbbbbbbb"
  release 0.2.0-aaaaaaaaaaaa server/fnkc-ctl server/install.sh server/refresh-trust-root.sh server/VERSION
  release 0.1.0-bbbbbbbbbbbb server/fnkc-ctl server/VERSION
  ln -s releases/0.2.0-aaaaaaaaaaaa "$p/current"
  ln -s releases/0.1.0-bbbbbbbbbbbb "$p/previous-release"
  chmod 0775 -- "$active"
  chmod 0644 -- "$active/server/fnkc-ctl" "$active/server/install.sh"
  chmod 4755 -- "$active/server/refresh-trust-root.sh"
  chmod 0664 -- "$active/MANIFEST"
  chmod 0757 -- "$previous/server"
  chmod 0666 -- "$previous/server/VERSION"

  run --separate-stderr admin status --json
  assert_status 0
  [ "$(jq -c '.release.active.problems | sort' <<<"$output")" = \
    '[".: unexpected mode 0775","MANIFEST: unexpected mode 0664","server/fnkc-ctl: unexpected mode 0644","server/install.sh: unexpected mode 0644","server/refresh-trust-root.sh: unexpected mode 4755"]' ]
  [ "$(jq -c '.release.previous.problems | sort' <<<"$output")" = \
    '["server/VERSION: unexpected mode 0666","server: unexpected mode 0757"]' ]

  run --separate-stderr admin status
  assert_status 0
  assert_output_contains '  ! active release: server/fnkc-ctl: unexpected mode 0644'
  assert_output_contains '  ! previous release: server: unexpected mode 0757 (install.sh --rollback refuses it)'
}

@test "remove-user: lists the remaining projects and volumes; a failed listing after revoking is a warning" {
  host
  run --separate-stderr admin remove-user bob --lose-work
  assert_status 0
  [ "$output" = "bob revoked; containers stopped, volumes kept for you to decide
  x: exited; volumes fnkcsh-bob-x-project
See what deleting one would lose: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-project bob <project>" ]
  # The listing fails after the revocation: still revoked, exit 0, the cause and a warning on stderr.
  : >"$FAKE_DIR/fail.volume-inspect"
  run --separate-stderr admin remove-user bob --lose-work
  assert_status 0
  [ "$output" = 'bob revoked; containers stopped, volumes kept for you to decide' ]
  [[ "$stderr" == *'cannot inspect volumes: Error: volume-inspect broke'* ]]
  [[ "$stderr" == *'warning: could not list what is left of bob; see sudo /opt/fnkc-ctl-sh/fnkc-ctl admin projects bob'* ]]
}

@test "status: a project with only a stale container (no volumes) is listed and flagged; so is one beside a live container" {
  container fnkcsh.stale.alice.s alice s false
  container fnkcsh-alice-a alice a true 4294967296
  container fnkcsh.stale.alice.a alice a false
  # Spoofed: a stale name with other labels
  container fnkcsh.stale.alice.q alice other false
  run --separate-stderr admin status
  assert_status 0
  assert_output_contains "  s: no container
    stale container: fnkcsh.stale.alice.s ("
  assert_output_contains "  a: running"
  assert_output_contains "    stale container: fnkcsh.stale.alice.a ("
  [[ "$output" != *"stale.alice.q"* && "$output" != *"  q:"* ]]
  run --separate-stderr admin status --json
  [ "$(jq -r '.projects[] | select(.project == "s") | .stale' <<<"$output")" = fnkcsh.stale.alice.s ]
}
