#!/usr/bin/env bash
# Integration (CI, the runner's Docker): `fnkc-ctl agent connect` against a real environment image, in a container
# set up the way `start` sets it up: the server's own container.sh (create_args, ensure_volumes, ensure_network,
# container_setup, create_container, copy_scripts, so the real container/entrypoint.sh and every hardening flag),
# then start.sh's readiness check (READY_HEALTH within READY_CHECKS × READY_POLL_SECONDS, read from start.sh).
# Checks:
#   0. container/*.R parse with the image's own R
#   1. a login as analyst works over `docker exec -i <id> /usr/sbin/sshd -i`, with the host key pinned
#   2. the session is an sshd process of analyst, so the idle watch (ps -u analyst -o comm=) counts it
#   3. TCP forwarding works over the stream (Positron forwards its server port; here -W to a test-only sshd on
#      127.0.0.1:2222 in the container, since the entrypoint runs no listening sshd)
#   4. the container publishes no port and nothing listens on port 22 in it
#   5. requireProvenance with a mark of another policy, a stopped container: refused, nothing on stdout
#   6. removing the user's key ends an open session within the recheck interval, and its sshd processes go away
#
# Fixed names (user cir7, project connect): do not run this next to another copy of itself on one Docker host.
set -euo pipefail
shopt -s inherit_errexit

REPO="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
# A published environment image with positron.* labels (Positron 2026.07.1-5 built on the base r-env@sha256:13f9a16c...
# of positron-remote's project template @ 9ff6fca), so start's check_positron runs against what start accepts.
IMAGE=ghcr.io/fnkc-stats/r-env@sha256:9c100ee5a4d6d6641e6e370a6e8510a70c95b72764dce2575496d2fe0a2f72c2
USER_NAME=cir7
PROJECT=connect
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

step "0. container/*.R parse with the image's R"
want="$(find "$REPO/container" -maxdepth 1 -name '*.R' -type f | wc -l)"
((want > 0)) || fail "no container/*.R files"
# shellcheck disable=SC2016 # R code, not shell
out="$(docker run --rm --network none --user 65534:65534 --cap-drop ALL \
  --security-opt no-new-privileges -e HOME=/tmp -v "$REPO/container:/fnkc:ro" --entrypoint Rscript -- "$IMAGE" \
  --vanilla -e 'for (f in list.files("/fnkc", pattern = "[.]R$", full.names = TRUE)) {
    invisible(parse(f, keep.source = FALSE)); cat("parsed", basename(f), "\n") }' 2>&1)" ||
  fail "R could not parse container/*.R: $out"
printf '%s\n' "$out"
(($(grep -c '^parsed ' <<<"$out") == want)) || fail "parsed fewer than $want files"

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

step "1. login over docker exec sshd -i"
out="$(project_ssh 'id -un; hostname')" || fail "ssh through the gateway failed"
[[ "$out" == $'analyst\n'"$PROJECT" ]] || fail "unexpected login output: $out"
echo "ok: $out"

step "2. the session is an sshd process of analyst (idle watch)"
out="$(project_ssh 'ps -u analyst -o comm=')" || fail "ssh failed"
grep -qE '^sshd(-session)?$' <<<"$out" || fail "no sshd process of analyst during a session: $out"
echo "ok"

step "3. TCP forwarding over the stream"
# A test-only target on the container's loopback (Positron's server plays this part); same host keys
docker exec -d --user root -- "$C" /usr/sbin/sshd -D -p 2222 -o ListenAddress=127.0.0.1 ||
  fail "test sshd on 2222 did not start"
# listening <hex port>: the container's /proc/net/tcp has that local port in state 0A (LISTEN)
listening() {
  local tcp
  tcp="$(docker exec -- "$C" cat /proc/net/tcp)" || fail "cannot read the container's /proc/net/tcp"
  grep -qE "^ *[0-9]+: [0-9A-F]+:$1 [0-9A-F]+:0000 0A " <<<"$tcp"
}
for ((i = 0; i < 50; i++)); do
  if listening 08AE; then break; fi
  sleep 0.2
done
out="$(ssh "${SSH_OPTS[@]}" \
  -o "ProxyCommand=ssh ${SSH_OPTS[*]} -o ProxyCommand='$work/proxy $work/agent.json' -W 127.0.0.1:2222 analyst@$PROJECT" \
  "analyst@$PROJECT" 'echo forwarded')" || fail "forwarding through the stream failed"
[[ "$out" == forwarded ]] || fail "unexpected forwarding output: $out"
echo "ok"

step "4. no published port"
ports="$(docker inspect -f '{{json .NetworkSettings.Ports}}' -- "$C")"
[[ "$(jq -c '[to_entries[] | select(.value != null)]' <<<"$ports")" == '[]' ]] || fail "published ports: $ports"
if listening 0016; then fail "something listens on port 22 in the container: $(docker exec -- "$C" ps -ef)"; fi
echo "ok"

step "5. refusals: another provenance policy"
rc=0
err="$("$work/proxy" "$work/agent-other.json" </dev/null 2>&1 >"$work/stdout")" || rc=$?
((rc == 1)) && [[ ! -s "$work/stdout" ]] || fail "provenance refusal: status $rc, stdout $(<"$work/stdout")"
[[ "$err" == *'no current verified-image mark'* ]] || fail "provenance refusal: $err"
echo "ok: $err"

step "6. removing the key ends an open session"
project_ssh 'sleep 300' >/dev/null 2>"$work/session.err" &
session=$!
sleep 5
kill -0 "$session" 2>/dev/null || fail "session ended early: $(<"$work/session.err")"
mv -- "$work/keys/$USER_NAME.pub" "$work/removed.pub"
ended=0
for _ in $(seq 20); do
  if ! kill -0 "$session" 2>/dev/null; then
    ended=1
    break
  fi
  sleep 1
done
((ended)) || fail "session still open 20 s after the key was removed"
wait "$session" || true
grep -q 'was removed or changed' "$work/session.err" || fail "no revocation message: $(<"$work/session.err")"
gone=0
for _ in $(seq 15); do
  if ! docker exec -- "$C" ps -u analyst -o comm= | grep -qE '^sshd(-session)?$'; then
    gone=1
    break
  fi
  sleep 1
done
((gone)) || fail "sshd processes of analyst left after revocation: $(docker exec -- "$C" ps -ef)"
mv -- "$work/removed.pub" "$work/keys/$USER_NAME.pub"
echo "ok"

step "5. refusals: stopped container"
docker stop -t 10 -- "$C" >/dev/null
rc=0
err="$("$work/proxy" "$work/agent.json" </dev/null 2>&1 >"$work/stdout")" || rc=$?
((rc == 1)) && [[ ! -s "$work/stdout" ]] || fail "stopped: status $rc"
[[ "$err" == "Error: project '$PROJECT' is not running; reopen it from Positron and try again" ]] || fail "stopped: $err"
echo "ok: $err"

step "all connect checks passed"
