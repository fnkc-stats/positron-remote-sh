#!/usr/bin/env bash
# connect <project>: the raw SSH stream to the user's own running project container (docs/spec.md «connect»;
# src/agent.ts connectProject). No JSON reply: stdin and stdout carry the container's sshd; a refusal is one
# "Error: …" line on stderr (serve.sh) and exit 1.
#
# The stream is `docker exec -i <container id> /usr/sbin/sshd -i`: sshd in inetd mode, started inside the container
# by Docker, so the container publishes no port and the gateway pipes nothing over the network (plan «What changes»,
# confirmed by test/integration/connect.sh against a real environment image under the full hardening flags). The
# exec'd sshd keeps the container's capabilities, no-new-privileges, cgroup limits and its own host keys (the ones
# start pins for the client), and its sessions are analyst's sshd processes, which the idle watch counts.
#
# Checks, in this order: the container under the user's project name exists, passes the ownership predicate
# (is_owned) and runs; with requireProvenance it carries the current verified-image mark. The exec then targets the
# container's ID from that same inspect, so a container replaced in between is never entered. While the stream runs,
# the user's key is read again every 5 s; when it is gone or changed, the stream ends (offboarding also ends
# transports that are already open).

source "$FNKC_LIB/request.sh"
# shellcheck source=server/lib/config.sh
source "$FNKC_LIB/config.sh"
# shellcheck source=server/lib/docker.sh
source "$FNKC_LIB/docker.sh"

# Seconds between key rechecks. serve.sh starts this file with an environment of its own, so only a test that runs
# the file directly can shorten it.
: "${FNKC_CONNECT_RECHECK_SECONDS:=5}"
is_match '[1-9][0-9]{0,2}' "$FNKC_CONNECT_RECHECK_SECONDS" 3 || die "connect: invalid recheck interval"

project="${1-}"
check_project "$project"
config_require "$FNKC_AGENT_CONFIG"

# current_key: the user's enrolled key as serve.sh reads it (trimmed), or nothing when the file is gone or unreadable.
current_key() {
  local file="$FNKC_KEYS_DIR/$FNKC_USER.pub" key
  [[ -f "$file" && -r "$file" ]] || return 0
  key="$(head -c 16385 -- "$file" 2>/dev/null)" || return 0
  key="${key#"${key%%[![:space:]]*}"}"
  key="${key%"${key##*[![:space:]]}"}"
  printf '%s' "$key"
}

enrolled="$(current_key)"
[[ -n "$enrolled" ]] || fail "no SSH key for user '$FNKC_USER' on this host"

name="$(project_container "$FNKC_USER" "$project")"
json="$(docker_inspect container "$name")"
[[ -n "$json" ]] || fail 'project is not running'
is_owned container "$FNKC_USER" "$project" "$json" || fail "refusing container not owned by this user/project: $name"
running="$(jq -r '.[0].State.Running == true' <<<"$json")"
[[ "$running" == true ]] || fail 'project is not running'

if [[ "$CFG_REQUIRE_PROVENANCE" == true ]]; then
  # The image the container was created from (FNKC_IMAGE_DIGEST in its environment) and this host's policy must be
  # the ones its fnkcsh.provenance mark records (agent.ts createArgs sets both).
  marked="$(jq -r --arg label "$LABEL_PROVENANCE" --arg repo "$CFG_PROVENANCE_REPOSITORY" \
    --arg workflow "$CFG_PROVENANCE_WORKFLOW" '
      .[0] as $c
      | ([($c.Config.Env // [])[] | strings | select(startswith("FNKC_IMAGE_DIGEST="))
          | ltrimstr("FNKC_IMAGE_DIGEST=")][0] // "") as $image
      | $image != "" and (($c.Config.Labels // {})[$label] == "\($image)|\($repo)|\($workflow)")' <<<"$json")"
  [[ "$marked" == true ]] ||
    fail 'project has no current verified-image mark; stop and reopen it to verify provenance'
fi

id="$(jq -r '.[0].Id | strings' <<<"$json")"
is_match '[0-9a-f]{64}' "$id" 64 || die "cannot inspect container: unexpected ID from docker"

# The stream. A background job's stdin would be /dev/null, so the request's stdin goes to it through fd 3. Whatever
# ends this script (a refusal, serve killed) ends the stream and the key watch with it. The only docker call without
# a deadline (docker.sh): it lasts as long as the SSH connection, and the key watch or the client's EOF ends it.
stream='' watch=''
stop_jobs() {
  local p
  for p in "$stream" "$watch"; do [[ -z "$p" ]] || kill -TERM "$p" 2>/dev/null || true; done
}
trap stop_jobs EXIT
trap 'exit 129' HUP
trap 'exit 143' TERM
exec 3<&0
docker exec -i --user root -- "$id" /usr/sbin/sshd -i <&3 3<&- &
stream=$!
exec 3<&-

# The key watch: ends the stream when the user's key is gone or changed.
revoked="$FNKC_REQ_DIR/connect-revoked"
(
  while sleep "$FNKC_CONNECT_RECHECK_SECONDS"; do
    kill -0 "$stream" 2>/dev/null || exit 0
    if [[ "$(current_key)" != "$enrolled" ]]; then
      : >"$revoked"
      kill -TERM "$stream" 2>/dev/null || true
      exit 0
    fi
  done
) </dev/null >/dev/null 2>&1 &
watch=$!

rc=0
wait "$stream" || rc=$?
stream=''
kill -TERM "$watch" 2>/dev/null || true
wait "$watch" 2>/dev/null || true
watch=''

[[ ! -e "$revoked" ]] || fail "the SSH key of user '$FNKC_USER' was removed or changed; connection closed"
# 125: docker itself failed (container gone, daemon error); 126/127: sshd could not be run. Any other status is
# sshd's own when the connection ended, which is not an error of the request (connectProject resolves on close).
case "$rc" in
  125 | 126 | 127) fail "cannot reach the project's sshd (docker exec status $rc)" ;;
esac
exit 0
