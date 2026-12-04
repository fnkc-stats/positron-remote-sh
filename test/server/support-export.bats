#!/usr/bin/env bats
# shellcheck disable=SC2154 # output and stderr are set by bats' run

bats_require_minimum_version 1.5.0

setup() {
  load '../helpers/common'
  setup_fakes journalctl
  export FNKC_LOG=stderr
}

support_export() {
  bash "$REPO_ROOT/server/admin/support-export.sh" "$@"
}

journal_message() {
  jq -cn --arg m "$1" --arg t '1795341600123456' '{MESSAGE:$m,__REALTIME_TIMESTAMP:$t}'
}

@test "support-export defaults to a redacted JSON report for this server's tag" {
  local data
  data="$(journal_message 'user=anna from=10.0.0.7 command=start project=sensitive-study revision=secret-sha image=private/image result=error code=quota ms=812 client=0.4.149 ctl=0.4.150 positron=2026.11.1-4 created=false updatePending=true warnings="one /home/anna | two" error="path /srv/secret" unknown="another secret"')"
  data+=$'\n'"$(journal_message 'command=private-project result=error error="timed out waiting for /srv/private" client="1.0 /etc/passwd"')"
  data+=$'\n'"$(journal_message 'command=start error="cut')"
  data+=$'\n''not json'
  fake_reply -o "$data" -- journalctl

  run --separate-stderr support_export --json
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
  assert_called journalctl -q --no-pager -t fnkc-ctl-sh -o json --since=-1d
  jq -e --arg version "$(cat "$REPO_ROOT/server/VERSION")" '
    .ctl == $version and .since == "-1d" and .identifiers == false and .skipped == 1
    and .requests == [
      {time:"2026-11-22T10:00:00Z", command:"start", result:"error", ms:"812", client:"0.4.149",
       ctl:"0.4.150", positron:"2026.11.1-4", created:"false", updatePending:"true", category:"quota", warnings:2},
      {time:"2026-11-22T10:00:00Z", command:"other", result:"error", category:"busy"}
    ]' <<<"$output"
}

@test "support-export prints text by default and counts warnings without printing their text" {
  fake_reply -o "$(journal_message 'command=stop result=ok ms=100 warnings="one | two"')" -- journalctl

  run support_export --since '2026-11-22 10:00'
  [ "$status" -eq 0 ]
  assert_called journalctl -q --no-pager -t fnkc-ctl-sh -o json '--since=2026-11-22 10:00'
  [[ "${lines[0]}" == '# fnkc-ctl support export:'*'users, addresses, projects, images and messages omitted' ]]
  [ "${lines[1]}" = 'time=2026-11-22T10:00:00Z command=stop result=ok ms=100 warnings=2' ]
}

@test "support-export includes identifiers on request and keeps warnings off JSON stdout" {
  local data
  data="$(jq -cn --arg m 'user=anna command=start result=error code=busy error="caf\u00e9 \"quote\"\\path" key=SHA256:abc' \
    '{MESSAGE:[$m | gsub("\\\\u00e9"; "\u00e9") | explode[] | if . == 233 then 195, 169 else . end]}')"
  fake_reply -o "$data" -- journalctl

  run --separate-stderr support_export --identifiers --json --since=-7d
  [ "$status" -eq 0 ]
  [[ "$stderr" == *'review it before sharing'* ]]
  jq -e '
    .identifiers and .since == "-7d"
    and .requests == [{user:"anna", command:"start", result:"error", code:"busy", category:"busy",
                       error:"caf\u00e9 \"quote\"\\path", key:"SHA256:abc"}]' <<<"$output"
}

@test "support-export rejects invalid arguments before calling journalctl" {
  run support_export --since --identifiers
  [ "$status" -ne 0 ]
  [[ "$output" == *'usage:'* || "$output" == *'invalid --since'* ]]
  run support_export --since $'today\nprivate'
  [ "$status" -ne 0 ]
  run support_export --since today --unexpected
  [ "$status" -ne 0 ]
  refute_called journalctl
}

@test "support-export fails without emitting a partial report when journalctl fails" {
  fake_reply -s 1 -o "$(journal_message 'command=ping result=ok')" -e 'Failed to read the journal' -- journalctl

  run --separate-stderr support_export --json
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  [[ "$stderr" == *'Failed to read the journal'* ]]
  [[ "$stderr" == *'journalctl failed'* ]]
}
