#!/usr/bin/env bats
# client/fnkc: list, stop and doctor over a fake ssh (the gateway's replies come from files), hostile config and
# replies, and Git Bash paths (with fake uname and cygpath). Runs on Linux, macOS (bash 3.2) and Git Bash on Windows.

setup() {
  load '../helpers/common'
  setup_fakes
  FNKC="$REPO_ROOT/client/fnkc"
  export HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p -- "$HOME/.config/fnkc-ctl-sh" "$HOME/.ssh"
  unset FNKC_CTL_SH_CONFIG USERPROFILE
  CONFIG="$HOME/.config/fnkc-ctl-sh/config.json"
  # The fake ssh: the word after "--" is the destination, then "fnkc-ctl agent <request> ...". It answers from
  # $FAKE_DIR/replies/<destination>/<request>{,.stderr,.status}; no reply file means "Connection timed out".
  mkdir -p -- "$FAKE_DIR/ssh" "$FAKE_DIR/replies"
  cat >"$FAKE_DIR/ssh/run" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
while [ $# -gt 0 ] && [ "$1" != -- ]; do shift; done
shift
dest="$1" request="${4:-}"
f="$FAKE_DIR/replies/$dest/$request"
if [ ! -e "$f" ]; then
  echo "ssh: connect to host ${dest#*@} port 22: Connection timed out" >&2
  exit 255
fi
cat -- "$f"
[ ! -e "$f.stderr" ] || cat -- "$f.stderr" >&2
exit "$(cat -- "$f.status" 2>/dev/null || echo 0)"
EOF
  chmod +x "$FAKE_DIR/ssh/run"
}

# config <json>: the extension's config.json
config() { printf '%s\n' "$1" >"$CONFIG"; }
two_hosts() { config '{"hosts":[{"name":"one","ssh":"fnkc@one.example"},{"name":"two","ssh":"ssh://fnkc@two.example:2222/"}]}'; }

# reply <destination> <request> <stdout> [status] [stderr]
reply() {
  mkdir -p -- "$FAKE_DIR/replies/$1"
  printf '%s\n' "$3" >"$FAKE_DIR/replies/$1/$2"
  [ -z "${4:-}" ] || printf '%s\n' "$4" >"$FAKE_DIR/replies/$1/$2.status"
  [ -z "${5:-}" ] || printf '%s\n' "$5" >"$FAKE_DIR/replies/$1/$2.stderr"
}
PING_OK='{"ok":true,"result":{"version":"1.0.0","protocol":1,"minProtocol":1,"user":"anna","capabilities":["content-removal-v1","explicit-snapshot-v1","project-locks-v1","resumable-init-v1","image-provenance-v1","long-running-v1"]}}'
# ping_qualified <destination>: the compatible reply with the optional qualified stop capability.
ping_qualified() { reply "$1" ping "$(jq -c '.result.capabilities += ["qualified-stop-v1"]' <<<"$PING_OK")"; }

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=4)

@test "the client's PROJECT_RE is the server's project pattern, anchored" {
  local client server
  client="$(sed -n "s/^PROJECT_RE='\(.*\)'\$/\1/p" -- "$FNKC")"
  server="$(bash -c 'source "$FNKC_LIB/names.sh"; printf "%s" "$FNKC_PROJECT_RE"')"
  [ -n "$server" ]
  [ "$client" = "^$server\$" ]
}

@test "help, version and usage errors" {
  run "$FNKC" --help
  assert_status 0
  assert_output_contains "stop <project>"
  run "$FNKC" stop --help
  assert_status 0
  assert_output_contains "stop by project name on every configured host"
  assert_output_contains "use --host to select one host"
  run "$FNKC" --version
  assert_status 0
  assert_output_contains "fnkc "
  run "$FNKC"
  assert_status 2
  run "$FNKC" frobnicate
  assert_status 2
  assert_output_contains "unknown command frobnicate"
  run "$FNKC" list --bogus
  assert_status 2
  run "$FNKC" list extra
  assert_status 2
  refute_called ssh
}

@test "not set up: list and stop say where config.json comes from and call no host" {
  run "$FNKC" list
  assert_status 1
  assert_output_contains "not set up yet"
  assert_output_contains "config.json from your administrator"
  config '{"gitRemotes":[]}'
  run "$FNKC" stop thesis
  assert_status 1
  assert_output_contains "not set up yet"
  refute_called ssh
}

@test "a config file named by FNKC_CTL_SH_CONFIG or --config must exist" {
  FNKC_CTL_SH_CONFIG="$BATS_TEST_TMPDIR/none.json" run "$FNKC" list
  assert_status 1
  assert_output_contains "does not exist"
  run "$FNKC" --config "$BATS_TEST_TMPDIR/none.json" list
  assert_status 1
  assert_output_contains "does not exist"
}

@test "--config and FNKC_CTL_SH_CONFIG choose the file" {
  printf '%s\n' '{"hosts":[{"name":"alt","ssh":"fnkc@alt.example"}]}' >"$BATS_TEST_TMPDIR/alt.json"
  reply fnkc@alt.example list '{"ok":true,"result":[]}'
  FNKC_CTL_SH_CONFIG="$BATS_TEST_TMPDIR/alt.json" run "$FNKC" list
  assert_status 0
  assert_output_contains "(no projects)"
  run "$FNKC" --config "$BATS_TEST_TMPDIR/alt.json" list
  assert_status 0
  assert_called ssh "${SSH_OPTS[@]}" -- fnkc@alt.example fnkc-ctl agent list
}

@test "list: every host, with the port and the exact gateway words" {
  two_hosts
  reply fnkc@one.example list '{"ok":true,"result":[{"project":"thesis","container":"c1","running":true,"state":"running","image":"i","memory":"1.4GiB / 8GiB","stopsAt":"2026-12-01T12:00:00Z"}]}'
  reply fnkc@two.example list '{"ok":true,"result":[{"project":"survey","container":"c2","running":false,"state":"exited","image":"i"}]}'
  run "$FNKC" list
  assert_status 0
  assert_output_contains "thesis"
  assert_output_contains "1.4GiB / 8GiB"
  assert_output_contains "2026-12-01T12:00:00Z"
  [[ "$output" =~ two[[:space:]]+survey[[:space:]]+exited[[:space:]]+-[[:space:]]+- ]]
  assert_called ssh "${SSH_OPTS[@]}" -- fnkc@one.example fnkc-ctl agent list
  assert_called ssh "${SSH_OPTS[@]}" -p 2222 -- fnkc@two.example fnkc-ctl agent list
}

@test "list --host asks only that host; an unknown host is refused" {
  two_hosts
  reply fnkc@two.example list '{"ok":true,"result":[]}'
  run "$FNKC" list --host two
  assert_status 0
  [ "$(fake_calls ssh | wc -l | tr -d ' ')" = 1 ]
  run "$FNKC" --host three list
  assert_status 1
  assert_output_contains "no host named three"
  run "$FNKC" list --host '-oProxyCommand=x'
  assert_status 2
}

@test "list: a host that fails does not hide the others, and the exit status is 1" {
  two_hosts
  reply fnkc@two.example list '{"ok":true,"result":[{"project":"survey","container":"c2","running":true,"state":"running","image":"i"}]}'
  run "$FNKC" list
  assert_status 1
  assert_output_contains "one: could not list: ssh: connect to host one.example port 22: Connection timed out"
  assert_output_contains "survey"
}

@test "list: gateway errors, garbage and wrong shapes are failures" {
  config '{"hosts":[{"name":"one","ssh":"fnkc@one.example"}]}'
  reply fnkc@one.example list '{"ok":false,"error":"a lock was not free","code":"busy"}' 1
  run "$FNKC" list
  assert_status 1
  assert_output_contains "a lock was not free"
  reply fnkc@one.example list 'not json' 0 'Warning: something'
  run "$FNKC" list
  assert_status 1
  assert_output_contains "no answer from fnkc-ctl (exit code 0)"
  reply fnkc@one.example list '{"ok":true,"result":{"project":"x"}}'
  run "$FNKC" list
  assert_status 1
  assert_output_contains "unexpected answer"
}

@test "list: control characters from the host never reach the terminal" {
  config '{"hosts":[{"name":"one","ssh":"fnkc@one.example"}]}'
  reply fnkc@one.example list '{"ok":true,"result":[{"project":"a\u001b[31mb","container":"c","running":false,"state":"ex\nited\tx","image":"i"}]}'
  run "$FNKC" list
  assert_status 0
  [[ "$output" != *$'\e'* ]]
  assert_output_contains "a?[31mb"
  reply fnkc@one.example list '{"ok":false,"error":"bad\u001b]0;title\u0007"}' 1
  run "$FNKC" list
  assert_status 1
  [[ "$output" != *$'\e'* && "$output" != *$'\a'* ]]
}

@test "stop: hostile project names are refused before any ssh call" {
  two_hosts
  local bad
  for bad in -v ../x 'a b' 'a;b' $'a\nb' '.hidden' "$(printf 'a%.0s' {1..64})" $'\xd0\xb0' ''; do
    run "$FNKC" stop "$bad"
    assert_status 2
  done
  run "$FNKC" stop a b
  assert_status 2
  refute_called ssh
}

@test "stop: pings, stops on every host and reports each outcome" {
  config '{"hosts":[{"name":"one","ssh":"fnkc@one.example"},{"name":"two","ssh":"fnkc@two.example"},{"name":"three","ssh":"fnkc@three.example"},{"name":"four","ssh":"fnkc@four.example"}]}'
  local d
  for d in one two three four; do reply "fnkc@$d.example" ping "$PING_OK"; done
  reply fnkc@one.example stop '{"ok":true,"result":{"stopped":true,"outcome":"stopped"}}'
  reply fnkc@two.example stop '{"ok":true,"result":{"stopped":true,"outcome":"already-stopped"}}'
  reply fnkc@three.example stop '{"ok":true,"result":{"stopped":false}}'
  reply fnkc@four.example stop '{"ok":true,"result":{"stopped":true}}'
  run "$FNKC" stop thesis
  assert_status 0
  assert_output_contains "one: stopped"
  assert_output_contains "two: already stopped"
  assert_output_contains "three: no container"
  assert_output_contains "four: stopped"
  assert_called ssh "${SSH_OPTS[@]}" -- fnkc@one.example fnkc-ctl agent ping
  assert_called ssh "${SSH_OPTS[@]}" -- fnkc@one.example fnkc-ctl agent stop thesis
}

@test "stop: owner/name uses the first git remote's server, and a mismatch stays running" {
  config '{"hosts":[{"name":"one","ssh":"fnkc@one.example"}],"gitRemotes":["ssh://git@git.example:2221/team","https://other.example/team"]}'
  ping_qualified fnkc@one.example
  reply fnkc@one.example stop '{"ok":true,"result":{"stopped":false,"outcome":"other-repository"}}'
  run "$FNKC" stop 'a.ivanova/thesis.git'
  assert_status 0
  assert_output_contains "one: the container belongs to another repository, left running"
  assert_called ssh "${SSH_OPTS[@]}" -- fnkc@one.example fnkc-ctl agent stop thesis ssh://git@git.example:2221/a.ivanova/thesis.git
}

@test "stop: accepts Git URLs and maps a Gitea page using the matching git remote" {
  config '{"hosts":[{"name":"one","ssh":"fnkc@one.example"}],"gitRemotes":["ssh://git@first.example/team","git@GIT.example:other"]}'
  ping_qualified fnkc@one.example
  reply fnkc@one.example stop '{"ok":true,"result":{"stopped":true,"outcome":"stopped"}}'
  run "$FNKC" stop 'https://git.example:3000/team/thesis/src/branch/main?display=source'
  assert_status 0
  assert_called ssh "${SSH_OPTS[@]}" -- fnkc@one.example fnkc-ctl agent stop thesis git@GIT.example:team/thesis.git
  run "$FNKC" stop 'https://other.example/group/subgroup/thesis.git/'
  assert_status 0
  assert_called ssh "${SSH_OPTS[@]}" -- fnkc@one.example fnkc-ctl agent stop thesis https://other.example/group/subgroup/thesis.git
  run "$FNKC" stop 'git@other.example:thesis.git'
  assert_status 0
  assert_called ssh "${SSH_OPTS[@]}" -- fnkc@one.example fnkc-ctl agent stop thesis git@other.example:thesis.git
}

@test "stop: qualified stop skips hosts without the capability and still stops on supported hosts" {
  two_hosts
  reply fnkc@one.example ping "$PING_OK"
  ping_qualified fnkc@two.example
  reply fnkc@two.example stop '{"ok":true,"result":{"stopped":true,"outcome":"stopped"}}'
  run "$FNKC" stop 'ssh://git@git.example/team/thesis.git'
  assert_status 1
  assert_output_contains "one: could not check: host does not support qualified stop"
  assert_output_contains "two: stopped"
  refute grep -q ' fnkc@one.example fnkc-ctl agent stop ' "$FAKE_DIR/calls.log"
  assert_called ssh "${SSH_OPTS[@]}" -p 2222 -- fnkc@two.example fnkc-ctl agent stop thesis ssh://git@git.example/team/thesis.git
}

@test "stop: invalid repository arguments and missing gitRemotes are refused before SSH" {
  two_hosts
  run "$FNKC" stop 'team/thesis'
  assert_status 2
  assert_output_contains "gitRemotes"
  config '{"hosts":[{"name":"one","ssh":"fnkc@one.example"}],"gitRemotes":["ssh://git@git.example/team"]}'
  local bad
  for bad in 'team/.hidden' 'https://git.example/team/../thesis' 'https://user:pass@git.example/team/thesis' \
    'https://other.example/team/thesis;exit' 'https://git.example/' $'ssh://git@git.example/team/the\nsis'; do
    run "$FNKC" stop "$bad"
    assert_status 2
  done
  refute_called ssh
}

@test "stop: a busy or unreachable host makes exit 1, the others still stop" {
  config '{"hosts":[{"name":"one","ssh":"fnkc@one.example"},{"name":"two","ssh":"fnkc@two.example"},{"name":"three","ssh":"fnkc@three.example"}]}'
  reply fnkc@one.example ping "$PING_OK"
  reply fnkc@one.example stop '{"ok":false,"error":"thesis is busy: try again","code":"busy"}' 1
  reply fnkc@three.example ping "$PING_OK"
  reply fnkc@three.example stop '{"ok":true,"result":{"stopped":true,"outcome":"stopped"}}'
  run "$FNKC" stop thesis
  assert_status 1
  assert_output_contains "one: could not check: thesis is busy: try again"
  assert_output_contains "two: could not check: ssh: connect to host two.example"
  assert_output_contains "three: stopped"
}

@test "stop: an incompatible host gets no stop request" {
  config '{"hosts":[{"name":"one","ssh":"fnkc@one.example"}]}'
  reply fnkc@one.example ping '{"ok":true,"result":{"version":"0.1.0","protocol":1,"user":"anna","capabilities":["content-removal-v1"]}}'
  run "$FNKC" stop thesis
  assert_status 1
  assert_output_contains "incompatible protocol/capabilities"
  reply fnkc@one.example ping '{"ok":true,"result":{"version":"9.0.0","protocol":3,"minProtocol":2,"user":"anna","capabilities":[]}}'
  run "$FNKC" stop thesis
  assert_status 1
  [ -z "$(fake_calls ssh | grep ' stop ' || true)" ]
}

@test "config: hostile or broken host entries are refused before any ssh call" {
  local bad
  for bad in '"-oProxyCommand=x@h"' '"-v@h"' '"a@-h"' '"a@h:0"' '"a@h:70000"' '"a@h b"' '"a@h\nx"' '"a@h;id"' '"ssh://a@h:22/x"' '42'; do
    config "{\"hosts\":[{\"name\":\"one\",\"ssh\":$bad}]}"
    run "$FNKC" list
    assert_status 1
  done
  for bad in '{"hosts":[]}' '{"hosts":"one"}' '[1]' 'not json' '{"hosts":[{"name":"-x","ssh":"a@h"}]}' \
    '{"hosts":[{"name":"one","ssh":"a@h"},{"name":"one","ssh":"b@h"}]}' '{"hosts":[{"ssh":"a@h"}]}'; do
    config "$bad"
    run "$FNKC" list
    assert_status 1
    assert_output_contains "config"
  done
  refute_called ssh
}

@test "config: a host without ssh is Docker on this computer, which is not supported" {
  config '{"hosts":[{"name":"local"}]}'
  run "$FNKC" list
  assert_status 1
  assert_output_contains "Docker on this computer"
  refute_called ssh
}

@test "config: sshKey with ~ is passed to ssh when the file exists" {
  : >"$HOME/.ssh/team_key"
  config '{"hosts":[{"name":"one","ssh":"fnkc@one.example"}],"sshKey":"~/.ssh/team_key"}'
  reply fnkc@one.example list '{"ok":true,"result":[]}'
  run "$FNKC" list
  assert_status 0
  assert_called ssh "${SSH_OPTS[@]}" -i "$HOME/.ssh/team_key" -- fnkc@one.example fnkc-ctl agent list
  config '{"hosts":[{"name":"one","ssh":"fnkc@one.example"}],"sshKey":"~/.ssh/missing"}'
  run "$FNKC" list
  assert_status 0
  assert_called ssh "${SSH_OPTS[@]}" -- fnkc@one.example fnkc-ctl agent list
}

@test "Git Bash: config under %USERPROFILE%, Windows paths through cygpath" {
  setup_fakes uname cygpath
  fake_reply -o MINGW64_NT-10.0-26100 -- uname -s
  # cygpath -u -- X:/rest -> $BATS_TEST_TMPDIR/drive-x/rest
  local d
  export BATS_TEST_TMPDIR
  d="$(fake_dir cygpath)"
  printf '%s\n' '#!/usr/bin/env bash' 'p="$3"; d="${p%%:*}"; printf "%s\n" "$BATS_TEST_TMPDIR/drive-$(printf %s "$d" | tr A-Z a-z)/${p#?:/}"' >"$d/run"
  chmod +x "$d/run"
  local win="$BATS_TEST_TMPDIR/drive-c/Users/anna"
  mkdir -p -- "$win/.config/fnkc-ctl-sh" "$win/.ssh"
  : >"$win/.ssh/id_team"
  printf '%s\n' '{"hosts":[{"name":"one","ssh":"fnkc@one.example"}],"sshKey":"C:\\Users\\anna\\.ssh\\id_team"}' \
    >"$win/.config/fnkc-ctl-sh/config.json"
  reply fnkc@one.example list '{"ok":true,"result":[]}'
  USERPROFILE='C:\Users\anna' run "$FNKC" list
  assert_status 0
  assert_called cygpath -u -- C:/Users/anna
  assert_called ssh "${SSH_OPTS[@]}" -i "$win/.ssh/id_team" -- fnkc@one.example fnkc-ctl agent list
  # ~\ in sshKey is the same home folder
  printf '%s\n' '{"hosts":[{"name":"one","ssh":"fnkc@one.example"}],"sshKey":"~\\.ssh\\id_team"}' \
    >"$win/.config/fnkc-ctl-sh/config.json"
  USERPROFILE='C:\Users\anna' run "$FNKC" list
  assert_status 0
  [ "$(fake_calls ssh | grep -c -F -- "-i $win/.ssh/id_team")" = 2 ]
}

@test "Git Bash: a failing cygpath stops fnkc" {
  setup_fakes uname cygpath
  fake_reply -o MINGW64_NT-10.0-26100 -- uname -s
  fake_reply -s 1 -e "cygpath: broken" -- cygpath
  USERPROFILE='C:\Users\anna' run "$FNKC" list
  assert_status 1
  assert_output_contains "cannot convert the Windows path"
  refute_called ssh
}

@test "doctor: all good" {
  setup_fakes git gpg
  fake_reply -o "git version 2.47.0" -- git --version
  fake_reply -o "gpg (GnuPG) 2.4.5" -- gpg --version
  fake_reply -e "OpenSSH_9.9p1" -- ssh -V
  : >"$HOME/.ssh/id_ed25519.pub"
  config '{"hosts":[{"name":"one","ssh":"fnkc@one.example"}]}'
  reply fnkc@one.example ping "$PING_OK"
  run "$FNKC" doctor
  assert_status 0
  assert_output_contains "ok    ssh: OpenSSH_9.9p1"
  assert_output_contains "ok    git: git version 2.47.0"
  assert_output_contains "ok    Configuration: 1 host(s)"
  assert_output_contains "ok    SSH key: $HOME/.ssh/id_ed25519"
  assert_output_contains "ok    host one: fnkc-ctl 1.0.0 as anna at fnkc@one.example"
  [[ "$output" != *FAIL* ]]
}

@test "doctor: host key, refused key, incompatible host and missing setup are failures with a fix" {
  setup_fakes git gpg
  fake_reply -o "git version 2.47.0" -- git --version
  fake_reply -s 127 -- gpg
  fake_reply -e "OpenSSH_9.9p1" -- ssh -V
  config '{"hosts":[{"name":"a","ssh":"fnkc@a.example"},{"name":"b","ssh":"fnkc@b.example:2200"},{"name":"c","ssh":"fnkc@c.example"},{"name":"d","ssh":"fnkc@d.example"}]}'
  reply fnkc@a.example ping '' 255 'Host key verification failed.'
  reply fnkc@b.example ping '' 255 '@@@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @@@'
  reply fnkc@c.example ping '' 255 'fnkc@c.example: Permission denied (publickey).'
  reply fnkc@d.example ping '{"ok":true,"result":{"version":"0.1.0","protocol":1,"user":"anna","capabilities":[]}}'
  run "$FNKC" doctor
  assert_status 1
  assert_output_contains "FAIL  SSH key"
  assert_output_contains "does not know the host key of fnkc@a.example"
  assert_output_contains "fnkc@b.example:2200 has a different host key"
  assert_output_contains "your key is not accepted by fnkc@c.example"
  assert_output_contains "FAIL  host d: host runs fnkc-ctl 0.1.0 with incompatible"
}

@test "doctor: no or broken config.json is a failed check" {
  setup_fakes git gpg
  fake_reply -o "git version 2.47.0" -- git --version
  fake_reply -- gpg
  fake_reply -- ssh -V
  run "$FNKC" doctor
  assert_status 1
  assert_output_contains "FAIL  Configuration: no hosts in"
  config 'not json'
  run "$FNKC" doctor
  assert_status 1
  assert_output_contains "FAIL  Configuration: config:"
  [ -z "$(fake_calls ssh | grep ' agent ' || true)" ]
}
