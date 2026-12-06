#!/usr/bin/env bats
# server/fnkc-ctl serve: environment, command parsing, grammar, key recheck, stdin cap, dispatch, envelope, journal.

bats_require_minimum_version 1.5.0

setup() {
  load '../helpers/common'
  load '../helpers/gateway'
  setup_gateway
  # A request that would reach Docker: every refusal below must come before it.
  stub_request busy 'docker ps >/dev/null; jq -n --args "\$ARGS.positional" -- "$@"'
  stub_request stop 'jq -n --args "\$ARGS.positional" -- "$@"'
  stub_request remove-check 'echo "{}"'
}

ISO='^"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z"$'

@test "ping: PingResult in the ok envelope, exit 0, one journal line" {
  run --separate-stderr gateway 'agent ping'
  assert_status 0
  [[ "$(reply_field 'keys_unsorted')" == '["ok","result"]' ]]
  [[ "$(reply_field '.result | del(.trustRootRefreshed)')" == '{"version":"0.1.0-dev","protocol":1,"minProtocol":1,"capabilities":["checkout-query-v1","discard-replacement-v1","explicit-snapshot-v1","image-provenance-v1","project-locks-v1","resumable-init-v1"],"user":"alice","requiresProvenance":true}' ]]
  [[ "$(reply_field .result.trustRootRefreshed)" =~ $ISO ]]
  [[ "$(journal_lines)" =~ ^fnkc-ctl-sh\ user.info\ user=alice\ from=203.0.113.5\ command=ping\ ms=[0-9]+\ result=ok\ ctl=0.1.0-dev$ ]]
  refute_called docker
}

@test "ping: requireProvenance false leaves out trustRootRefreshed" {
  jq '.requireProvenance = false' "$GW_CONFIG" >"$GW_CONFIG.new" && mv "$GW_CONFIG.new" "$GW_CONFIG"
  run --separate-stderr gateway 'fnkc-ctl   agent	ping  '
  assert_status 0
  [[ "$(reply_field .result.requiresProvenance)" == false ]]
  [[ "$(reply_field '.result | has("trustRootRefreshed")')" == false ]]
}

@test "ping: capabilities are collected from the request files' declarations" {
  printf '# fnkc-capabilities: qualified-stop-v1\n' >>"$GW/requests/stop.sh"
  printf '# fnkc-capabilities: long-running-v1 checkout-query-v1\n' >>"$GW/requests/busy.sh"
  run --separate-stderr gateway 'agent ping'
  assert_status 0
  [[ "$(reply_field .result.capabilities)" == '["checkout-query-v1","discard-replacement-v1","explicit-snapshot-v1","image-provenance-v1","long-running-v1","project-locks-v1","qualified-stop-v1","resumable-init-v1"]' ]]
}

@test "not an agent command: Error on stderr, exit 1, no reply, journalled" {
  local cmd
  run --separate-stderr gateway 'ls -la'
  assert_status 1
  [[ -z "$output" && "$stderr" == "Error: unsupported command: "*'connect <project>'* ]]
  for cmd in '' 'agentping' 'fnkc-ctl fnkc-ctl agent ping' 'sh -c id' "$(printf 'x%.0s' {1..5000})"; do
    run --separate-stderr gateway "$cmd"
    assert_status 1
    [[ -z "$output" && "$stderr" == "Error: unsupported command: "* ]]
  done
  [[ "$(journal_lines | grep -c 'user.warning user=alice from=203.0.113.5 ms=[0-9]* result=error error="unsupported command')" -eq 6 ]]
  refute_called docker
}

@test "unknown request word, or a request without its file: code unknown-command" {
  rm -f -- "$GW/requests/list.sh"
  for cmd in 'agent' 'agent frobnicate' 'agent list' 'agent PING' 'agent ../ping' 'agent request'; do
    run --separate-stderr gateway "$cmd"
    assert_status 1
    [[ "$(reply_field '[.ok, .code]')" == '[false,"unknown-command"]' ]]
    local error
    error="$(reply_field .error)"
    [[ "$error" == '"unknown agent command: '* && "$error" == *'connect <project>'* ]]
    [[ "$error" != *', list,'* ]]
  done
  journal_lines | grep -q 'command=frobnicate .*result=error code=unknown-command'
}

@test "agent --help lists installed requests without dispatching them" {
  rm -f -- "$GW/requests/list.sh"
  run --separate-stderr gateway 'fnkc-ctl agent --help' <<<'unread input'
  assert_status 0
  local usage
  usage="$(reply_field .result.usage)"
  [[ "$usage" == *'connect <project>'* && "$usage" == *'stop <project> [<repository>]'* ]]
  [[ "$usage" != *', list,'* && -z "$stderr" ]]
  [[ "$(journal_lines)" == *'command=--help '*result=ok* ]]

  run --separate-stderr gateway 'agent --help ping'
  assert_status 1
  [[ "$(reply_field .error)" == '"too many arguments"' ]]

  rm -f -- "$GW_KEYS/alice.pub"
  run --separate-stderr gateway 'agent --help'
  assert_status 1
  [[ "$(reply_field .error)" == *"no SSH key for user 'alice' on this host"* ]]
  refute_called docker
}

@test "wrong word counts: src/serve.ts messages without a code" {
  stub_request remove 'echo "{}"'
  stub_request install-image 'echo "{}"'
  local -A want=(
    ['agent ping x']='too many arguments'
    ['agent stop']='stop: project name required'
    ['agent busy']='busy: project name required'
    ['agent busy a b']='too many arguments'
    ['agent stop a ssh://h/r b']='too many arguments'
    ['agent remove a']='remove: expected <project> <fingerprint from remove-check>'
    ['agent remove a 1234']='remove: expected <project> <fingerprint from remove-check>'
    ['agent install-image']='install-image: expected <image>'
  )
  local cmd
  for cmd in "${!want[@]}"; do
    run --separate-stderr gateway "$cmd"
    assert_status 1
    [[ "$output" == "$(jq -cn --arg e "${want[$cmd]}" '{ok: false, error: $e}')" ]] || {
      echo "$cmd: $output" >&2
      return 1
    }
  done
  refute_called docker
}

@test "hostile values are refused before any docker call" {
  local -a bad=(
    'a;id' '$(id)' '`id`' 'a|b' 'a&b' '>x' '-rf' '--help' '-' '.' '..' '../x' 'a/../b' '/etc' 'a\b' "a'b" 'a"b'
    'a*' 'a?' '[a]' '~root' '$HOME' "$(printf 'a%.0s' {1..64})" "$(printf 'a%.0s' {1..2000})"
    $'\xd0\xb0lice' $'\xef\xbd\x81bc' $'a\xc2\xa0b' $'a\x01b' $'a\x1b[2Jb'
  )
  local v
  for v in "${bad[@]}"; do
    run --separate-stderr gateway "agent busy $v"
    assert_status 1
    [[ "$(reply_field .ok)" == false && "$(reply_field 'has("code")')" == false ]] || {
      echo "accepted: $v -> $output" >&2
      return 1
    }
  done
  run --separate-stderr gateway $'agent busy a\nb'
  [[ "$(reply_field .error)" == '"too many arguments"' ]]
  refute_called docker
}

@test "repository: URL rules, no .. segment, trailing / removed" {
  local r
  for r in 'file:///etc/passwd' 'ext::sh' 'https://u:p@h/r' 'http://h/r' 'ssh://h/a/../b' 'https://h/..' '-uhttps://h/r' \
    'git@h:r;id'; do
    run --separate-stderr gateway "agent stop p $r"
    assert_status 1
    [[ "$(reply_field .error)" == '"repository '* ]] || {
      echo "accepted: $r -> $output" >&2
      return 1
    }
  done
  run --separate-stderr gateway 'agent stop p https://gitea.example/org/p.git//'
  assert_status 0
  [[ "$output" == '{"ok":true,"result":["p","https://gitea.example/org/p.git"]}' ]]
}

@test "image and fingerprint values" {
  stub_request install-image 'jq -n --arg i "$1" "\$i"'
  run --separate-stderr gateway 'agent install-image ghcr.io/x/env:1.0'
  assert_status 1
  [[ "$(reply_field .error)" == '"image must be pinned as repository@sha256:<64 lowercase hex digits>: ghcr.io/x/env:1.0"' ]]
  local d
  d="$(printf 'a%.0s' {1..64})"
  run --separate-stderr gateway "agent install-image ghcr.io/x/env@sha256:$d"
  assert_status 0
  [[ "$(reply_field .result)" == "\"ghcr.io/x/env@sha256:$d\"" ]]
  journal_lines | grep -q "command=install-image image=ghcr.io/x/env@sha256:$d"
}

@test "the user's key is rechecked on every request" {
  rm -- "$GW_KEYS/alice.pub"
  run --separate-stderr gateway 'agent ping'
  assert_status 1
  [[ "$output" == '{"ok":false,"error":"no SSH key for user '\''alice'\'' on this host"}' ]]
  printf 'command="id" ssh-ed25519 AAAA\n' >"$GW_KEYS/alice.pub"
  run --separate-stderr gateway 'agent busy p'
  assert_status 1
  [[ "$(reply_field .error)" == '"not an SSH public key'* ]]
  refute_called docker
}

@test "serve arguments and config: Error on stderr, no reply" {
  run --separate-stderr env -i SSH_ORIGINAL_COMMAND='agent ping' "$GW/fnkc-ctl" serve --agent-config "$GW_CONFIG"
  [[ "$status" -eq 1 && -z "$output" && "$stderr" == 'Error: serve: --user is required' ]]
  local u
  for u in Alice a-b 1a 'a b' "$(printf 'a%.0s' {1..33})"; do
    run --separate-stderr env -i SSH_ORIGINAL_COMMAND='agent ping' "$GW/fnkc-ctl" serve --user "$u" \
      --agent-config "$GW_CONFIG" --path "$GW_PATH"
    [[ "$status" -eq 1 && -z "$output" && "$stderr" == "Error: invalid user name: "* ]]
  done
  echo '{}' >"$GW_CONFIG"
  run --separate-stderr gateway 'agent ping'
  [[ "$status" -eq 1 && -z "$output" && "$stderr" == 'Error: server mode requires keysDir' ]]
  echo '{"keysDir": 1}' >"$GW_CONFIG"
  run --separate-stderr gateway 'agent ping'
  [[ "$status" -eq 1 && "$stderr" == 'Error: agent config: "keysDir" must be an absolute path' ]]
  run --separate-stderr gateway 'agent ping' --path 'relative:/bin'
  [[ "$status" -eq 1 && "$stderr" == 'Error: serve: --path must be'* ]]
}

@test "config: a missing default agent.json means all defaults, a missing --agent-config file is an error" {
  [[ ! -e /etc/fnkc-ctl-sh/agent.json ]] || skip 'this machine has /etc/fnkc-ctl-sh/agent.json'
  run --separate-stderr env -i SSH_ORIGINAL_COMMAND='agent ping' "$GW/fnkc-ctl" serve --user alice --path "$GW_PATH"
  [[ "$status" -eq 1 && -z "$output" && "$stderr" == 'Error: server mode requires keysDir' ]]
  : >"$FAKE_DIR/journal"
  run --separate-stderr gateway 'agent ping' --agent-config "$BATS_TEST_TMPDIR/none.json"
  [[ "$status" -eq 1 && -z "$output" && "$stderr" == "Error: cannot read $BATS_TEST_TMPDIR/none.json" ]]
  [[ "$(journal_lines)" == *" user=alice from=203.0.113.5 "*"cannot read $BATS_TEST_TMPDIR/none.json"* ]]
  refute_called docker
}

@test "config: requests see the agent.json serve read, as CFG_* and FNKC_* settings" {
  jq --arg t "$BATS_TEST_TMPDIR/root.jsonl" '.requireProvenance = false | .trustedRootFile = $t | .idleMinutes = 7' \
    "$GW_CONFIG" >"$GW_CONFIG.new" && mv -- "$GW_CONFIG.new" "$GW_CONFIG"
  stub_request list 'jq -cn --arg c "$FNKC_AGENT_CONFIG" --arg k "$FNKC_KEYS_DIR" --arg p "$FNKC_REQUIRE_PROVENANCE" \
    --arg t "$FNKC_TRUSTED_ROOT_FILE" --arg i "$CFG_IDLE_MINUTES" --arg f "$CFG_FILE" "[\$c, \$k, \$p, \$t, \$i, \$f]"'
  run --separate-stderr gateway 'agent list'
  assert_status 0
  [[ "$(reply_field .result)" == "$(jq -cn --arg c "$GW_CONFIG" --arg k "$GW_KEYS" \
    --arg t "$BATS_TEST_TMPDIR/root.jsonl" '[$c, $k, "false", $t, "7", $c]')" ]]
  # requireProvenance defaults to true when keysDir is set, trustedRootFile to the path under /etc.
  jq -n --arg k "$GW_KEYS" '{keysDir: $k}' >"$GW_CONFIG"
  stub_request list 'jq -cn --arg p "$FNKC_REQUIRE_PROVENANCE" --arg t "$FNKC_TRUSTED_ROOT_FILE" "[\$p, \$t]"'
  run --separate-stderr gateway 'agent list'
  assert_status 0
  [[ "$(reply_field .result)" == '["true","/etc/fnkc-ctl-sh/trusted-root.jsonl"]' ]]
  # FNKC_LOCK_DIR is lockDir (default under the account's home) and readonly: a request file cannot move its locks.
  jq -n --arg k "$GW_KEYS" --arg l "$BATS_TEST_TMPDIR/locks" '{keysDir: $k, lockDir: $l}' >"$GW_CONFIG"
  stub_request list '(FNKC_LOCK_DIR=/tmp/x) 2>/dev/null && exit 9; jq -cn --arg l "$FNKC_LOCK_DIR" "[\$l]"'
  run --separate-stderr gateway 'agent list'
  assert_status 0
  [[ "$(reply_field .result)" == "$(jq -cn --arg l "$BATS_TEST_TMPDIR/locks" '[$l]')" ]]
}

@test "environment: nothing from the caller reaches serve or its requests" {
  local marker="$BATS_TEST_TMPDIR/marker"
  printf 'touch %q\n' "$marker" >"$BATS_TEST_TMPDIR/evil.sh"
  stub_request list 'env | cut -d= -f1 | sort | jq -R . | jq -sc .'
  run --separate-stderr env -i SSH_ORIGINAL_COMMAND='agent list' SSH_CONNECTION='203.0.113.5 1 2 3' \
    BASH_ENV="$BATS_TEST_TMPDIR/evil.sh" ENV="$BATS_TEST_TMPDIR/evil.sh" "BASH_FUNC_jq%%=() { touch $marker; }" \
    FNKC_CORE_LOADED=1 FNKC_LOG_TAG=evil FNKC_LOG=stderr FNKC_REQ_DIR=/ PATH="/nonexistent:$GW_PATH" IFS=/ \
    LANG=C.UTF-8 LC_ALL=C.UTF-8 SHELLOPTS=xtrace CDPATH=/ GLOBIGNORE='*' TMPDIR=/nonexistent HOME=/ \
    "$GW/fnkc-ctl" serve --user alice --agent-config "$GW_CONFIG" --path "$GW_PATH"
  assert_status 0
  [[ ! -e "$marker" && -z "$stderr" ]]
  [[ "$(reply_field '.result - ["PWD", "SHLVL", "_"]')" == '["FNKC_AGENT_CONFIG","FNKC_LIB","FNKC_LOG","FNKC_LOG_TAG","FNKC_REQUEST","FNKC_REQ_DIR","FNKC_ROOT","FNKC_STDIN_FILE","FNKC_USER","FNKC_VERSION","HOME","LANG","LC_ALL","PATH","TMPDIR"]' ]]
  [[ "$(journal_lines)" == 'fnkc-ctl-sh user.info user=alice from=203.0.113.5 command=list ms='* ]]
}

@test "json stdin: capped at 2 MiB, no NUL bytes, handed over as a file" {
  stub_request start 'jq -c . "$FNKC_STDIN_FILE"'
  run --separate-stderr gateway 'agent start' <<<'{"project":"p"}'
  assert_status 0
  [[ "$output" == '{"ok":true,"result":{"project":"p"}}' ]]
  head -c $((2 * 1024 * 1024 + 1)) /dev/zero | tr '\0' ' ' >"$BATS_TEST_TMPDIR/big"
  run --separate-stderr gateway 'agent start' <"$BATS_TEST_TMPDIR/big"
  [[ "$status" -eq 1 && "$output" == '{"ok":false,"error":"request too large"}' ]]
  printf '{"project":"p\0"}' >"$BATS_TEST_TMPDIR/nul"
  run --separate-stderr gateway 'agent start' <"$BATS_TEST_TMPDIR/nul"
  [[ "$status" -eq 1 && "$output" == '{"ok":false,"error":"start: expected a JSON request on stdin"}' ]]
}

@test "failures surface: an injected docker failure, a bad result, fail helpers in subshells" {
  fake_reply -s 1 -e 'Cannot connect to the Docker daemon' -- docker ps
  run --separate-stderr gateway 'agent busy p'
  assert_status 1
  [[ "$output" == '{"ok":false,"error":"internal error: busy failed (status 1)"}' ]]
  journal_lines | grep -q 'user.warning .*command=busy project=p .*result=error error="internal error: busy failed (status 1)"'

  stub_request keep 'echo "not json"'
  run --separate-stderr gateway 'agent keep p'
  [[ "$status" -eq 1 && "$output" == '{"ok":false,"error":"internal error: keep gave no valid result"}' ]]

  stub_request keep 'x="$(fail_code busy "project p is busy")"; echo "{}"'
  run --separate-stderr gateway 'agent keep p'
  [[ "$status" -eq 1 && "$output" == '{"ok":false,"error":"project p is busy","code":"busy"}' ]]
  journal_lines | tail -1 | grep -q 'result=error code=busy error="project p is busy"'

  stub_request keep 'fail_code nope "x"'
  run --separate-stderr gateway 'agent keep p'
  [[ "$status" -eq 1 && "$(reply_field .error)" == '"internal error: keep failed (status 1)"' ]]
}

@test "refuse: a library refusal is the reply with its message and code, also from a subshell; the first counts" {
  stub_request keep 'refuse "refusing volume v: it holds a restored archive"'
  run --separate-stderr gateway 'agent keep p'
  [[ "$status" -eq 1 && "$output" == '{"ok":false,"error":"refusing volume v: it holds a restored archive"}' ]]
  journal_lines | tail -1 | grep -q 'result=error error="refusing volume v: it holds a restored archive"'

  stub_request keep 'x="$(refuse --code capacity "host capacity reserved or exhausted")"; refuse "second"'
  run --separate-stderr gateway 'agent keep p'
  [[ "$status" -eq 1 && "$output" == '{"ok":false,"error":"host capacity reserved or exhausted","code":"capacity"}' ]]

  # A code the protocol does not have is a broken invariant: internal error, not a reply with a made-up code.
  stub_request keep 'refuse --code nope "x"'
  run --separate-stderr gateway 'agent keep p'
  [[ "$status" -eq 1 && "$(reply_field .error)" == '"internal error: keep failed (status 1)"' ]]

  # With FNKC_REFUSE_DIES=1 (a check the caller handles itself) nothing is recorded: the caller's own answer counts.
  stub_request keep '(FNKC_REFUSE_DIES=1; refuse "skipped candidate") 2>/dev/null || true; fail "the real reason"'
  run --separate-stderr gateway 'agent keep p'
  [[ "$status" -eq 1 && "$output" == '{"ok":false,"error":"the real reason"}' ]]
  stub_request keep '(FNKC_REFUSE_DIES=1; refuse "skipped candidate") 2>/dev/null || true; echo "{}"'
  run --separate-stderr gateway 'agent keep p'
  [[ "$status" -eq 0 && "$output" == '{"ok":true,"result":{}}' ]]
}

@test "refuse --code busy: status 75 and a busy reply; a busy status the caller catches is not the answer" {
  stub_request keep 'refuse --code busy "operation is busy; timed out waiting for x.kernel"'
  run --separate-stderr gateway 'agent keep p'
  [[ "$status" -eq 1 && "$output" == '{"ok":false,"error":"operation is busy; timed out waiting for x.kernel","code":"busy"}' ]]
  journal_lines | tail -1 | grep -q 'result=error code=busy error="operation is busy; timed out waiting for x.kernel"'

  # Caught, with or without FNKC_REFUSE_DIES: the status is 75 and the request's own answer counts.
  stub_request keep 'rc=0; (refuse --code busy "operation is busy; a") 2>/dev/null || rc=$?
    (FNKC_REFUSE_DIES=1; refuse --code busy "operation is busy; b") 2>/dev/null || rc=$((rc + $?))
    ((rc == 150)) && jq -n "{caught: true}"'
  run --separate-stderr gateway 'agent keep p'
  [[ "$status" -eq 0 && "$output" == '{"ok":true,"result":{"caught":true}}' ]]

  # The busy file is not an error record: a later refusal is the answer.
  stub_request keep '(refuse --code busy "operation is busy; a") 2>/dev/null || true; fail "the real reason"'
  run --separate-stderr gateway 'agent keep p'
  [[ "$status" -eq 1 && "$output" == '{"ok":false,"error":"the real reason"}' ]]
}

@test "a held lock: code busy with lock.sh's message, not an internal error" {
  local locks="$BATS_TEST_TMPDIR/locks" fd
  jq --arg l "$locks" '.lockDir = $l' "$GW_CONFIG" >"$GW_CONFIG.new" && mv -- "$GW_CONFIG.new" "$GW_CONFIG"
  mkdir -m 700 -- "$locks"
  : >"$locks/project-alice-p.kernel"
  exec {fd}<"$locks/project-alice-p.kernel"
  flock -n "$fd"
  # No FNKC_LOCK_DIR in the request file: request.sh sets it from lockDir.
  stub_request keep 'source "$FNKC_LIB/lock.sh"
    lock_acquire "$(project_lock "$FNKC_USER" "$1")" 0.2; echo "{}"'
  run --separate-stderr gateway 'agent keep p'
  exec {fd}<&-
  assert_status 1
  [[ "$output" == "$(jq -cn --arg e "operation is busy; timed out waiting for $locks/project-alice-p.kernel" \
    '{ok: false, error: $e, code: "busy"}')" ]]
  journal_lines | tail -1 | grep -q 'command=keep project=p .*result=error code=busy error="operation is busy; timed out'
  # Free again: the same request goes through.
  run --separate-stderr gateway 'agent keep p'
  [[ "$status" -eq 0 && "$output" == '{"ok":true,"result":{}}' ]]

  # A request that still ends with the busy status (75) without a recorded error is answered busy too.
  stub_request keep 'exit 75'
  run --separate-stderr gateway 'agent keep p'
  [[ "$status" -eq 1 && "$output" == '{"ok":false,"error":"operation is busy; a lock was not free in time","code":"busy"}' ]]
}

@test "envelope shapes: imageMissing and checkoutPins only with their codes" {
  stub_request start 'fail_image_missing "image missing" "ghcr.io/x/env@sha256:ab" arm64'
  run --separate-stderr gateway 'agent start' <<<'{}'
  [[ "$output" == '{"ok":false,"error":"image missing","code":"image-missing","imageMissing":{"image":"ghcr.io/x/env@sha256:ab","arch":"arm64"}}' ]]
  stub_request start 'fail_checkout_pins "pins another" "ghcr.io/x/env@sha256:cd"'
  run --separate-stderr gateway 'agent start' <<<'{}'
  [[ "$output" == '{"ok":false,"error":"pins another","code":"checkout-pins","checkoutPins":"ghcr.io/x/env@sha256:cd"}' ]]
  stub_request start 'fail "plain"'
  run --separate-stderr gateway 'agent start' <<<'{}'
  [[ "$output" == '{"ok":false,"error":"plain"}' ]]
}

@test "connect: raw stdout, refusals on stderr without a reply" {
  stub_request connect 'printf "SSH-2.0-test\n"'
  run --separate-stderr gateway 'agent connect p'
  [[ "$status" -eq 0 && "$output" == 'SSH-2.0-test' ]]
  run --separate-stderr gateway 'agent connect ../p'
  [[ "$status" -eq 1 && -z "$output" && "$stderr" == "Error: invalid project name: '../p'" ]]
  run --separate-stderr gateway 'agent connect'
  [[ "$status" -eq 1 && -z "$output" && "$stderr" == 'Error: connect requires exactly one project' ]]
}

@test "journal: request fields and warnings join the line" {
  stub_request keep 'journal_set until "2026-11-28 10:00"; warn "first"; warn "second"; echo "{}"'
  run --separate-stderr gateway 'agent keep p'
  assert_status 0
  [[ "$stderr" == $'Warning: first\nWarning: second' ]]
  [[ "$(journal_lines)" =~ command=keep\ project=p\ until=\"2026-11-28\ 10:00\"\ ms=[0-9]+\ result=ok\ warnings=\"first\ \|\ second\" ]]
}

@test "docker errors: a failed docker call's stderr goes to the journal only, never to the reply or stderr" {
  # A mixed inspect failure in find_owned: docker's stderr names another user's object.
  fake_reply -o $'id1\nid2' -- docker ps -aq --no-trunc
  fake_reply -s 1 -e $'Error: No such object: id1\nError: permission denied on fnkcsh-bob-secret' -- docker container inspect
  stub_request keep 'source "$FNKC_LIB/docker.sh"; x="$(find_owned container "$FNKC_USER" p)"; echo "{}"'
  run --separate-stderr gateway 'agent keep p'
  assert_status 1
  [[ "$output" == '{"ok":false,"error":"cannot inspect containers: docker failed with exit code 1 (details in the server journal)"}' ]]
  [[ "$output$stderr" != *bob* ]]
  journal_lines | tail -1 | grep -qF 'docker: Error: No such object: id1?Error: permission denied on fnkcsh-bob-secret'

  # A refusal through fail gets the same generic text; a timeout still says so.
  fake_reply -s 3 -e 'Error: volume fnkcsh-bob-x is in use' -- docker volume rm
  stub_request keep 'source "$FNKC_LIB/docker.sh"; docker_capture -- volume rm -- v; fail "cannot delete v: $(_docker_why)"'
  run --separate-stderr gateway 'agent keep p'
  assert_status 1
  [[ "$output" == '{"ok":false,"error":"cannot delete v: docker failed with exit code 3 (details in the server journal)"}' ]]
  [[ "$output$stderr" != *bob* ]]
  journal_lines | tail -1 | grep -q 'result=error error=.*warnings="docker: Error: volume fnkcsh-bob-x is in use"'
  stub_request keep 'source "$FNKC_LIB/docker.sh"; DOCKER_STATUS=124 DOCKER_ERR=bob; fail "x: $(_docker_why)"'
  run --separate-stderr gateway 'agent keep p'
  [[ "$output" == '{"ok":false,"error":"x: operation timed out"}' ]]
}
