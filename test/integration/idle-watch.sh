#!/usr/bin/env bash
# Integration (CI, the runner's Docker): container/idle-watch.sh and `fnkc-projects busy` / `data` inside a real
# container, set up the way `start` sets it up (same steps as connect.sh). The bats tests fake ps and the CPU
# counter; this checks the real cgroup cpu.stat, the real ps and the real sshd sessions. The watch runs with a
# 1-second interval and a spare `sleep` as its stop target (not PID 1), as root through docker exec.
# Checks:
#   1. the container's /sys/fs/cgroup/cpu.stat has a usage_usec line the watch can read
#   2. no session, no CPU: the watch stops its target after the idle minutes
#   3. an open SSH session (real sshd, low CPU) keeps it alive and is counted in the state file
#   4. no session, a CPU-bound process of analyst: not stopped, busy=1 and a CPU share in the state file
#   5. `fnkc-projects busy` lists that process, and nothing once it is gone
#   6. `fnkc-projects data` reports none, locked and unlocked for a git-crypt-marked checkout
#
# Fixed names (user cir8, project idle): do not run this next to another copy of itself on one Docker host.
set -euo pipefail
shopt -s inherit_errexit

REPO="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
# The same published environment image as connect.sh.
IMAGE=ghcr.io/fnkc-stats/r-env@sha256:9c100ee5a4d6d6641e6e370a6e8510a70c95b72764dce2575496d2fe0a2f72c2
USER_NAME=cir8
PROJECT=idle
REPOSITORY="ssh://git@git.example.invalid/$USER_NAME/$PROJECT.git"
REVISION=0123456789abcdef0123456789abcdef01234567
C="fnkcsh-$USER_NAME-$PROJECT"
NET="$C-net"
MARK="$IMAGE|fnkc-stats/positron-remote|.github/workflows/positron.yml"

work=''
cleanup() {
  local v
  docker rm -f -- "$C" >/dev/null 2>&1 || true
  docker network rm -- "$NET" >/dev/null 2>&1 || true
  # The extensions volume's name depends on the image's Positron build: every volume of this fixture's project.
  while IFS= read -r v; do
    [[ "$v" =~ ^fnkcsh-(ext-)?$USER_NAME-$PROJECT-[A-Za-z0-9-]+$ ]] || continue
    docker volume rm -- "$v" >/dev/null 2>&1 || true
  done < <(docker volume ls -q --filter "label=fnkcsh.user=$USER_NAME" --filter "label=fnkcsh.project=$PROJECT" ||
    true)
  [[ -z "$work" ]] || rm -rf -- "$work"
}
trap cleanup EXIT

step() { printf '\n==> %s\n' "$*"; }
fail() {
  printf 'FAIL: %s\n' "$*" >&2
  docker logs --tail 40 -- "$C" >&2 2>&1 || true
  exit 1
}

cleanup
work="$(mktemp -d)"

# start.sh's readiness, read from the file rather than copied, so this check follows it.
start_sh="$REPO/server/requests/start.sh"
line="$(grep -E '^readonly READY_HEALTH=' -- "$start_sh")" || fail "no READY_HEALTH in $start_sh"
[[ "$line" =~ ^readonly\ READY_HEALTH=\'([^\']+)\'$ ]] || fail "unexpected READY_HEALTH line: $line"
READY_HEALTH="${BASH_REMATCH[1]}"
line="$(grep -E '^readonly READY_CHECKS=' -- "$start_sh")" || fail "no READY_CHECKS in $start_sh"
[[ "$line" =~ ^readonly\ READY_CHECKS=([0-9]+)\ READY_POLL_SECONDS=([0-9]+(\.[0-9]+)?)( |$) ]] ||
  fail "unexpected READY_CHECKS line: $line"
READY_CHECKS="${BASH_REMATCH[1]}" READY_POLL_SECONDS="${BASH_REMATCH[2]}"

step "pull $IMAGE for the Docker host architecture"
docker pull -- "$IMAGE" >/dev/null

step "keys and gateway config"
ssh-keygen -q -t ed25519 -N '' -C "$USER_NAME@ci" -f "$work/id"
mkdir -p -- "$work/keys"
cp -- "$work/id.pub" "$work/keys/$USER_NAME.pub"
# keysDir set: requireProvenance defaults to true, so create_args writes the provenance mark connect checks.
jq -n --arg k "$work/keys" --arg l "$work/locks" '{keysDir: $k, lockDir: $l}' >"$work/agent.json"
jq '.provenanceRepository = "someone/else"' "$work/agent.json" >"$work/agent-other.json"

step "create and start $C as start does (server/lib/container.sh)"
export FNKC_LIB="$REPO/server/lib" FNKC_LOG=stderr
# shellcheck source=server/lib/core.sh
source "$FNKC_LIB/core.sh"
# shellcheck source=server/lib/config.sh
source "$FNKC_LIB/config.sh"
config_require "$work/agent.json"
# shellcheck source=server/lib/container.sh
source "$FNKC_LIB/container.sh"
container_host
image_json="$(docker image inspect -- "$IMAGE")"
image_id="$(jq -r '.[0].Id // "" | strings' <<<"$image_json")"
arch="$(image_arch "$image_json")"
[[ "$arch" == "$HOST_ARCH" ]] || fail "image architecture $arch"
built="$(jq -r '.[0].Config.Labels // {} | [.["positron.version"], .["positron.commit"]] | map(strings) | join(" ")' \
  <<<"$image_json")"
read -r positron_version positron_commit _ <<<"$built"
# start refuses an image without a Positron server: the pinned image must carry the labels.
[[ -n "${positron_commit-}" ]] || fail "$IMAGE has no positron.version/positron.commit labels"
check_positron "$image_json" "$IMAGE" "$positron_version" "$positron_commit"
ext="$(extensions_volume "$USER_NAME" "$PROJECT" "$arch" "$positron_commit")"
create_args "$USER_NAME" "$PROJECT" "$REPOSITORY" "$IMAGE" "$arch" "$(<"$work/id.pub")" "$ext" "$HOST_CPUS"
setup="$(container_setup "$image_id")"
ensure_volumes "$USER_NAME" "$PROJECT" "$(project_volume "$USER_NAME" "$PROJECT" project)" \
  "$(project_volume "$USER_NAME" "$PROJECT" data)" "$(project_volume "$USER_NAME" "$PROJECT" library)" "$ext"
network_id="$(ensure_network "$USER_NAME" "$PROJECT")"
id="$(create_container "$setup" "$REVISION" "$image_id" "$network_id")"
copy_scripts "$id"
mark="$(docker inspect -f '{{index .Config.Labels "fnkcsh.provenance"}}' -- "$id")"
[[ "$mark" == "$MARK" ]] || fail "provenance mark: $mark"
docker start -- "$id" >/dev/null

step "readiness as start checks it ($READY_CHECKS checks, $READY_POLL_SECONDS s apart)"
hostkey=''
for ((i = 0; i < READY_CHECKS; i++)); do
  [[ "$(docker inspect -f '{{.State.Running}}' -- "$id")" == true ]] || fail "container failed to start"
  why=''
  if hostkey="$(docker exec -- "$id" cat /etc/ssh/ssh_host_ed25519_key.pub 2>&1)" &&
    why="$(docker exec -- "$id" sh -c "$READY_HEALTH" 2>&1)"; then
    break
  fi
  why="${why:-$hostkey}" hostkey=''
  sleep "$READY_POLL_SECONDS"
done
[[ -n "$hostkey" ]] || fail "not ready after $READY_CHECKS checks: $why"
echo "ok: ready after $((i + 1)) checks"
[[ "$hostkey" =~ ^(ssh-ed25519\ [A-Za-z0-9+/]+=*)( .*)?$ ]] || fail "unexpected host key: $hostkey"
printf 'fnkcsh-%s %s\n' "$PROJECT" "${BASH_REMATCH[1]}" >"$work/known_hosts"

# The ProxyCommand: the gateway's forced command as sshd would run it (fnkc-ctl clears the environment itself).
cat >"$work/proxy" <<EOF
#!/usr/bin/env bash
exec env SSH_ORIGINAL_COMMAND='agent connect $PROJECT' SSH_CONNECTION='127.0.0.1 1 127.0.0.1 22' \\
  $(printf '%q' "$REPO/server/fnkc-ctl") serve --user $USER_NAME --agent-config "\${1:?config}"
EOF
chmod 755 -- "$work/proxy"

SSH_OPTS=(-F /dev/null -i "$work/id" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes
  -o "UserKnownHostsFile=$work/known_hosts" -o "HostKeyAlias=fnkcsh-$PROJECT" -o ConnectTimeout=30)
project_ssh() {
  ssh "${SSH_OPTS[@]}" -o "ProxyCommand=$work/proxy $work/agent.json" "analyst@$PROJECT" "$@"
}

# watch_run <idle minutes> <seconds to let it run>: the watch in the container with a spare target process.
# Prints the watch's output, rc=<status> (124: still running at the end), target=alive|stopped, then the state file.
watch_run() {
  docker exec -u root -- "$C" bash -c '
    sleep 300 & t=$!
    rc=0
    env FNKC_IDLE_MINUTES="$1" FNKC_IDLE_INTERVAL=1 FNKC_IDLE_STOP_PID="$t" FNKC_IDLE_STATE=/tmp/idle-t \
      FNKC_IDLE_KEEP=/tmp/keep-t FNKC_IDLE_JOBS=/tmp/jobs-t timeout "$2" fnkc-idle-watch 2>&1 || rc=$?
    echo "rc=$rc"
    if kill -0 "$t" 2>/dev/null; then echo target=alive; kill "$t"; else echo target=stopped; fi
    cat /tmp/idle-t 2>/dev/null || echo "no state"
    rm -f /tmp/idle-t /tmp/idle-t.tmp /tmp/keep-t' _ "$1" "$2"
}
state_value() { sed -n "s/^$1=//p" <<<"$2" | head -n 1; }

step "1. the real cpu.stat"
out="$(docker exec -u root -- "$C" cat /sys/fs/cgroup/cpu.stat)" || fail "cannot read cpu.stat"
grep -qE '^usage_usec [0-9]+$' <<<"$out" || fail "no usage_usec line in cpu.stat: $out"
echo "ok"

step "2. idle: the target is stopped after 3 checks"
out="$(watch_run 3 40)" || fail "watch_run failed: $out"
grep -qx 'rc=0' <<<"$out" || fail "idle watch did not end by itself: $out"
grep -qx 'target=stopped' <<<"$out" || fail "target not stopped: $out"
grep -q 'idle for 3 minutes' <<<"$out" || fail "no idle message: $out"
[[ "$(state_value sessions "$out")" == 0 ]] || fail "sessions not 0: $out"
echo "ok"

step "3. an SSH session keeps it alive"
project_ssh 'sleep 120' >/dev/null 2>"$work/session.err" &
session=$!
sleep 5
kill -0 "$session" 2>/dev/null || fail "session ended early: $(<"$work/session.err")"
out="$(watch_run 2 8)" || fail "watch_run failed: $out"
grep -qx 'rc=124' <<<"$out" || fail "watch ended with an open session: $out"
grep -qx 'target=alive' <<<"$out" || fail "target stopped with an open session: $out"
n="$(state_value sessions "$out")"
[[ "$n" =~ ^[1-9][0-9]*$ ]] || fail "open session not counted: $out"
[[ "$(state_value idle "$out")" == 0 ]] || fail "idle counted with a session: $out"
echo "ok: sessions=$n"
# End the session from inside: the remote command exits and sshd closes the session. Killing $session alone
# only ends the subshell running project_ssh, not ssh, the proxy or the remote command.
docker exec -u root -- "$C" pkill -u analyst -x sleep || fail "cannot end the session's sleep"
wait "$session" 2>/dev/null || true
gone=0
for _ in $(seq 20); do
  # All processes, as idle-watch counts them (ps -u exits 1 on an empty selection)
  procs="$(docker exec -- "$C" ps -e -o user=,comm=)" || fail "ps failed in the container"
  if ! grep -qE '^[[:space:]]*analyst[[:space:]]+sshd(-session)?[[:space:]]*$' <<<"$procs"; then
    gone=1
    break
  fi
  sleep 1
done
((gone)) || fail "sshd processes of analyst did not go away: $(docker exec -- "$C" ps -ef)"

step "4. no session, a CPU-bound process: not stopped, busy"
docker exec -d -u analyst -- "$C" timeout 30 bash -c 'while :; do :; done'
sleep 2
out="$(watch_run 2 8)" || fail "watch_run failed: $out"
grep -qx 'rc=124' <<<"$out" || fail "watch ended while a process was computing: $out"
grep -qx 'target=alive' <<<"$out" || fail "target stopped while busy: $out"
[[ "$(state_value sessions "$out")" == 0 ]] || fail "sessions not 0: $out"
[[ "$(state_value busy "$out")" == 1 ]] || fail "not busy: $out"
cpu="$(state_value cpu "$out")"
[[ "$cpu" =~ ^[0-9]+$ ]] && ((cpu >= 5)) || fail "cpu share not measured: $out"
echo "ok: cpu=$cpu%"

step "5. fnkc-projects busy"
out="$(docker exec -u analyst -- "$C" fnkc-projects busy)" || fail "busy failed"
grep -qE '^[0-9]+ [0-9]+ .*while' <<<"$out" || fail "busy does not list the loop: $out"
echo "ok: $out"
docker exec -u root -- "$C" pkill -f 'while :; do' || true
sleep 1
out="$(docker exec -u analyst -- "$C" fnkc-projects busy)" || fail "busy failed"
[[ -z "$out" ]] || fail "busy lists something in a quiet container: $out"
echo "ok: nothing"

step "6. fnkc-projects data"
data() { docker exec -u analyst -w /tmp/dp -- "$C" fnkc-projects data; }
docker exec -u analyst -- "$C" bash -c 'rm -rf /tmp/dp && mkdir /tmp/dp && git -C /tmp/dp init -q' ||
  fail "git init failed"
[[ "$(data)" == none ]] || fail "data: expected none, got $(data)"
docker exec -u analyst -- "$C" bash -c \
  'cd /tmp/dp && echo "*.enc filter=git-crypt diff=git-crypt" >.gitattributes && echo x >a.enc && git add .gitattributes a.enc'
[[ "$(data)" == locked ]] || fail "data: expected locked, got $(data)"
docker exec -u analyst -- "$C" bash -c 'cd /tmp/dp && mkdir -p .git/git-crypt/keys && echo k >.git/git-crypt/keys/default'
[[ "$(data)" == unlocked ]] || fail "data: expected unlocked, got $(data)"
echo "ok"

step "all idle-watch checks passed"
