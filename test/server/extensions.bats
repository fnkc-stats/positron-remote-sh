#!/usr/bin/env bats
# server/lib/extensions.sh: the extensions volume's helpers (state check, ownership with the seccomp profile,
# preparation), their argv, the failures that stop a start and those that only warn, hostile arguments and the
# preparation script itself in sh with a fake Positron server.

setup() {
  load '../helpers/common'
  setup_fakes
  export FNKC_LOG=stderr
  export AGENT_JSON="$BATS_TEST_TMPDIR/agent.json"
  printf '%s\n' '{"keysDir": "/k", "skipExtensions": ["ms-python.", "B.x"]}' >"$AGENT_JSON"
  fake_reply -o '' -- docker ps -a --format
  fake_reply -- docker rm
  # docker run: each helper answers from $FAKE_DIR/ext/<step>.out, .err, .status (default: empty, 0); the step is
  # told by its script (check, owner, uid, prepare).
  mkdir -p -- "$FAKE_DIR/ext"
  local d
  d="$(fake_dir docker run)"
  cat >"$d/run" <<'EOF'
#!/usr/bin/env bash
step=''
for a in "$@"; do
  case "$a" in
    'f=/ext/.fnkc-ctl;'*) step=check ;;
    'chown 1000:1000 /ext'*) step=owner ;;
    'stat -c %u /ext') step=uid ;;
    'set -e'*) step=prepare ;;
  esac
done
f="$FAKE_DIR/ext/$step"
[[ ! -f "$f.out" ]] || cat -- "$f.out"
[[ ! -f "$f.err" ]] || cat -- "$f.err" >&2
exit "$(cat -- "$f.status" 2>/dev/null || echo 0)"
EOF
  chmod +x -- "$d/run"
}

IMG_ID="sha256:$(printf 'b%.0s' {1..64})"
COMMIT="$(printf '2%.0s' {1..40})"
VERSION=2026.07.1-5
EXT='fnkcsh-ext-alice-a.b-x64-222222222222'
WANT="$VERSION;b.x,ms-python."

# step <name> [status] [stdout] [stderr]: how the helper of that step answers.
step() {
  printf '%s' "${2:-0}" >"$FAKE_DIR/ext/$1.status"
  printf '%s' "${3-}" >"$FAKE_DIR/ext/$1.out"
  printf '%s' "${4-}" >"$FAKE_DIR/ext/$1.err"
}

# prepare [arg...]: prepare_extensions with the settings loaded and request.sh's info and warn as plain lines.
prepare() {
  local -a a=(alice a.b "$IMG_ID" x64 "$EXT" "$VERSION" "$COMMIT")
  (($# == 0)) || a=("$@")
  bash -c 'source "$FNKC_LIB/config.sh"; config_require "$AGENT_JSON" /home/x
    info() { printf "info: %s\n" "$*" >&2; }
    warn() { printf "warn: %s\n" "$*" >&2; }
    source "$FNKC_LIB/extensions.sh"; prepare_extensions "$@"' prepare "${a[@]}"
}

# helper_runs: the steps' docker run calls, one line each, without the name, labels and HELPER_OPTIONS.
helper_runs() {
  grep '^docker run ' "$FAKE_DIR/calls.log" | sed -E 's/^docker run .* --cpus 1 //'
}

# script_of <step script>: shell-quoted as fake-command logs it.
q() { printf '%q' "$1"; }
ext_const() { bash -c 'source "$FNKC_LIB/config.sh"; config_require "$AGENT_JSON" /home/x
  source "$FNKC_LIB/extensions.sh"; printf "%s" "${!1}"' ext_const "$1"; }

@test "prepare_extensions: no skip list, no helper (Positron's own bootstrap installs everything)" {
  printf '%s\n' '{"keysDir": "/k", "skipExtensions": []}' >"$AGENT_JSON"
  run prepare
  assert_status 0
  [ -z "$output" ]
  refute grep -q '^docker' "$FAKE_DIR/calls.log"
}

@test "prepare_extensions: a volume prepared for this version and skip list is only checked, read-only" {
  step check 0 "$WANT"
  run prepare
  assert_status 0
  [ -z "$output" ]
  [ "$(helper_runs | wc -l)" -eq 1 ]
  [ "$(helper_runs)" = "--platform linux/amd64 --user 1000:1000 --memory 64m --pids-limit 16 -v $EXT:/ext:ro --entrypoint sh $IMG_ID -c $(q "$(ext_const EXT_CHECK)")" ]
  [[ "$(grep '^docker run ' "$FAKE_DIR/calls.log")" == "docker run --rm --name fnkcsh.ext.alice.a.b."*" --label fnkcsh.helper=ext "* ]]
}

@test "prepare_extensions: another state gives the volume to the analyst under the profile, then prepares it" {
  step check 0 "$VERSION;ms-python."
  step prepare 0 '' $'removed ms-python.python\nremoved b.x.y\n'
  run prepare alice a.b "$IMG_ID" arm64 "$EXT" "$VERSION" "$COMMIT"
  local PROFILE="$FNKC_LIB/../ext-owner-seccomp.json"
  assert_status 0
  [ "$(helper_runs | wc -l)" -eq 3 ]
  [ "$(helper_runs | sed -n 2p)" = "--platform linux/arm64 --user 0:0 --cap-add CHOWN --cap-add DAC_READ_SEARCH --security-opt $(q "seccomp=$PROFILE") --workdir / --memory 128m --pids-limit 16 -v $EXT:/ext --entrypoint sh $IMG_ID -c $(q "$(ext_const EXT_OWNER)")" ]
  [ "$(helper_runs | sed -n 3p)" = "--platform linux/arm64 --user 1000:1000 --memory 1g --pids-limit 128 --tmpfs $(q /tmp:rw,nosuid,nodev,size=256m,mode=1777) -v $EXT:/ext --entrypoint sh $IMG_ID -c $(q "$(ext_const EXT_SCRIPT)") sh /home/analyst/.positron-server/bin/$COMMIT $(q "$WANT") $(q 'b.x ms-python.')" ]
  [ "$output" = $'info: Preparing Positron extensions for your containers (once per Positron version)\ninfo:   removed ms-python.python\ninfo:   removed b.x.y' ]
  [ -f "$PROFILE" ]
}

@test "prepare_extensions: without the profile, only CHOWN and a warning" {
  FNKC_EXT_SECCOMP="$BATS_TEST_TMPDIR/none.json" run prepare
  assert_status 0
  assert_output_contains 'warn: ext-owner-seccomp.json is not installed next to fnkc-ctl (reinstall it with install.sh)'
  [[ "$(helper_runs | sed -n 2p)" == "--platform linux/amd64 --user 0:0 --cap-add CHOWN --workdir / "* ]]
  refute grep -q 'DAC_READ_SEARCH\|seccomp=' "$FAKE_DIR/calls.log"
}

@test "prepare_extensions: a state check that runs out of time stops the start; its helper is removed" {
  step check 124
  run prepare
  assert_status 1
  assert_output_contains "could not read the extensions volume's state: timed out after 20 s"
  [ "$(helper_runs | wc -l)" -eq 1 ]
  grep -q '^docker rm -f -- fnkcsh\.ext\.alice\.a\.b\.' "$FAKE_DIR/calls.log"
}

@test "prepare_extensions: an ownership step that fails stops the start with Docker's error; nothing is prepared" {
  step owner 125 '' 'docker: Error response from daemon: opening seccomp profile failed'
  run prepare
  assert_status 1
  assert_output_contains 'could not give the extensions volume to the analyst: docker: Error response from daemon: opening seccomp profile failed'
  [ "$(helper_runs | wc -l)" -eq 2 ]
}

@test "prepare_extensions: an ownership step out of time with /ext the analyst's only warns; no preparation" {
  step owner 124
  step uid 0 $'1000\n'
  run prepare
  assert_status 0
  assert_output_contains 'warn: could not give the extensions volume to the analyst: timed out after 60 s; starting without preparing the extensions volume (the next Open after a stop tries again)'
  [ "$(helper_runs | wc -l)" -eq 3 ]
  [[ "$(helper_runs | sed -n 3p)" == *" -v $EXT:/ext:ro --entrypoint sh $IMG_ID -c $(q 'stat -c %u /ext')" ]]
}

@test "prepare_extensions: an ownership step out of time with /ext still root's, or unreadable, stops the start" {
  step owner 137
  step uid 0 $'0\n'
  run prepare
  assert_status 1
  assert_output_contains 'could not give the extensions volume to the analyst: timed out after 60 s, and /ext belongs to uid 0'
  step uid 0 $'0; rm -rf /\n' 'stat: odd'
  run prepare
  assert_status 1
  assert_output_contains 'timed out after 60 s, and /ext could not be checked: stat: odd'
  refute grep -q 'rm -rf' <<<"$output"
  step uid 124
  run prepare
  assert_status 1
  assert_output_contains "could not check the extensions volume's owner: timed out after 20 s"
}

@test "prepare_extensions: a preparation that fails or runs out of time only warns" {
  step prepare 1 '' 'could not install ms-toolsai.jupyter'
  run prepare
  assert_status 0
  assert_output_contains 'info:   could not install ms-toolsai.jupyter'
  assert_output_contains 'warn: could not prepare extensions: could not install ms-toolsai.jupyter; starting without preparing the extensions volume'
  step prepare 124
  run prepare
  assert_status 0
  assert_output_contains 'warn: could not prepare extensions: timed out after 300 s; stop the project and open it again to continue (installed extensions are kept); starting without'
}

@test "prepare_extensions: an exit outside the expected codes in the preparation warns and removes the helper" {
  step prepare 125 '' 'docker: Error response from daemon: no space left'
  run prepare
  assert_status 0
  assert_output_contains 'warn: could not prepare extensions: docker: Error response from daemon: no space left'
  [ "$(grep -c '^docker rm -f -- fnkcsh\.ext\.' "$FAKE_DIR/calls.log")" -eq 1 ]
}

@test "prepare_extensions: hostile or foreign arguments die before Docker is called" {
  local other='fnkcsh-ext-bob-a.b-x64-222222222222'
  run prepare alice a.b 'img;id' x64 "$EXT" "$VERSION" "$COMMIT"
  assert_status 1
  run prepare alice a.b "$IMG_ID" x64 "$other" "$VERSION" "$COMMIT"
  assert_status 1
  run prepare alice a.b "$IMG_ID" x64 'fnkcsh-alice-a.b-project' "$VERSION" "$COMMIT"
  assert_status 1
  run prepare alice a.b "$IMG_ID" mips "$EXT" "$VERSION" "$COMMIT"
  assert_status 1
  run prepare alice a.b "$IMG_ID" x64 "$EXT" '1;2' "$COMMIT"
  assert_status 1
  run prepare alice a.b "$IMG_ID" x64 "$EXT" "$VERSION" '../x'
  assert_status 1
  refute grep -q '^docker' "$FAKE_DIR/calls.log"
}

# --- the preparation script in sh -------------------------------------------------------------------------------

# run_script <want> <skip>: EXT_SCRIPT in sh with /ext moved to $E and a fake Positron server in $B.
run_script() {
  local s
  s="$(ext_const EXT_SCRIPT)"
  s="${s//E=\/ext/E=\"\$EXT_TEST_DIR\"}"
  EXT_TEST_DIR="$E" run sh -c "$s" sh "$B" "$1" "$2"
}

@test "EXT_SCRIPT: installs the bundled extensions not skipped, removes skipped ones, writes .version and its state" {
  B="$BATS_TEST_TMPDIR/server" E="$BATS_TEST_TMPDIR/ext"
  mkdir -p "$B/bin" "$B/extensions/bootstrap" "$E"
  : >"$B/extensions/bootstrap/ms-python.python-2026.1.0.vsix"
  : >"$B/extensions/bootstrap/Positron.r-1.2.3.vsix"
  : >"$B/extensions/bootstrap/B.X.tool-0.1.vsix"
  cat >"$B/bin/positron-server" <<EOF
#!/bin/sh
echo "\$*" >>"$BATS_TEST_TMPDIR/cli.log"
[ "\$3" != --list-extensions ] || printf 'positron.r\nms-python.debugpy\n'
EOF
  chmod +x "$B/bin/positron-server"
  run_script "$VERSION;b.x,ms-python." 'b.x ms-python.'
  assert_status 0
  [ "$output" = 'removed ms-python.debugpy' ]
  [ "$(cat "$E/.version")" = "$VERSION" ]
  [ "$(cat "$E/.fnkc-ctl")" = "$VERSION;b.x,ms-python." ]
  grep -q -- "--install-extension $B/extensions/bootstrap/Positron.r-1.2.3.vsix" "$BATS_TEST_TMPDIR/cli.log"
  refute grep -qF -e 'bootstrap/ms-python' -e 'bootstrap/B.X' "$BATS_TEST_TMPDIR/cli.log"
  # Prepared: the next run changes nothing.
  : >"$BATS_TEST_TMPDIR/cli.log"
  run_script "$VERSION;b.x,ms-python." 'b.x ms-python.'
  assert_status 0
  [ ! -s "$BATS_TEST_TMPDIR/cli.log" ]
  # A failed install stops before the state is written.
  printf '#!/bin/sh\nexit 3\n' >"$B/bin/positron-server"
  run_script "$VERSION;other" 'other'
  assert_status 1
  # (skipped() lowercases the id it reports, as in positron-remote)
  [ "$output" = 'could not install b.x.tool' ]
  [ "$(cat "$E/.fnkc-ctl")" = "$VERSION;b.x,ms-python." ]
}
