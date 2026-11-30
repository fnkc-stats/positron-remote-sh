#!/usr/bin/env bash
# Integration (CI, the runner's Docker): `fnkc-ctl agent connect` against a real environment image run with the full
# hardening flags of a project container (positron-remote src/agent.ts createArgs, minus the published port, which
# the sshd -i path does not need). Checks with a real OpenSSH client through the gateway as ProxyCommand:
#   1. a login as analyst works over `docker exec -i <id> /usr/sbin/sshd -i`, with the host key pinned
#   2. the session is an sshd process of analyst, so the idle watch (ps -u analyst -o comm=) counts it
#   3. TCP forwarding works over the stream (Positron forwards its server port; here -W to the container's port 22)
#   4. the container publishes no port
#   5. requireProvenance with a mark of another policy, a stopped container: refused, nothing on stdout
#   6. removing the user's key ends an open session within the recheck interval, and its sshd processes go away
#
# Fixed names (user cir7, project connect): do not run this next to another copy of itself on one Docker host.
set -euo pipefail
shopt -s inherit_errexit

REPO="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
# The environment image of positron-remote's project template (project-template/container.json @ 9ff6fca).
IMAGE=ghcr.io/fnkc-stats/r-env@sha256:13f9a16cc0fdae21e96a08d3fb7b1e937360de80991c0318ac7dda512514e24d
USER_NAME=cir7
PROJECT=connect
C="fnkcsh-$USER_NAME-$PROJECT"
NET="$C-net"
VOLUMES=("$C-project" "$C-data" "$C-library")
MARK="$IMAGE|fnkc-stats/positron-remote|.github/workflows/positron.yml"
CAPS=(AUDIT_WRITE CHOWN DAC_OVERRIDE FOWNER KILL NET_BIND_SERVICE SETGID SETUID SYS_CHROOT)
H=/home/analyst

work=''
cleanup() {
  docker rm -f -- "$C" >/dev/null 2>&1 || true
  docker network rm -- "$NET" >/dev/null 2>&1 || true
  docker volume rm -- "${VOLUMES[@]}" >/dev/null 2>&1 || true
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

step "pull $IMAGE"
docker pull --platform linux/amd64 -- "$IMAGE" >/dev/null

step "keys and gateway config"
ssh-keygen -q -t ed25519 -N '' -C "$USER_NAME@ci" -f "$work/id"
mkdir -p -- "$work/keys"
cp -- "$work/id.pub" "$work/keys/$USER_NAME.pub"
jq -n --arg k "$work/keys" --arg l "$work/locks" '{keysDir: $k, lockDir: $l}' >"$work/agent.json"
jq '.provenanceRepository = "someone/else"' "$work/agent.json" >"$work/agent-other.json"

# The SSH part of positron-remote's ctl/container/entrypoint.sh (R9 ports the whole file): the login key, mount
# points owned by analyst, fresh host keys, sshd's privilege separation directory, sshd -D.
cat >"$work/entrypoint" <<'EOF'
#!/bin/sh
set -e
U=analyst
H="/home/$U"
install -d -m 700 -o "$U" -g "$U" "$H/.ssh"
printf '%s\n' "$SSH_PUBLIC_KEY" > "$H/.ssh/authorized_keys"
chown "$U:$U" "$H/.ssh/authorized_keys"
chmod 600 "$H/.ssh/authorized_keys"
for d in "$H/.positron-server" "$H/.positron-server/data" "$H/.fnkc-library" "$H/$FNKC_PROJECT"; do
  if [ -d "$d" ] && [ "$(stat -c %u "$d")" = 0 ]; then chown "$U:$U" "$d"; fi
done
ssh-keygen -A >/dev/null
mkdir -p /run/sshd
/usr/sbin/sshd -D -e &
SSHD=$!
trap 'kill -TERM "$SSHD"; wait "$SSHD"; exit 0' TERM INT
wait "$SSHD"
EOF
chmod 755 -- "$work/entrypoint"

step "create $C with the hardening flags"
docker network create --label fnkcsh.managed=1 --label "fnkcsh.user=$USER_NAME" --label "fnkcsh.project=$PROJECT" \
  -- "$NET" >/dev/null
for v in "${VOLUMES[@]}"; do
  docker volume create --label fnkcsh.managed=1 --label "fnkcsh.user=$USER_NAME" --label "fnkcsh.project=$PROJECT" \
    -- "$v" >/dev/null
done
cap_args=()
for c in "${CAPS[@]}"; do cap_args+=(--cap-add "$c"); done
docker create --name "$C" --hostname "$PROJECT" \
  --label fnkcsh.managed=1 --label "fnkcsh.user=$USER_NAME" --label "fnkcsh.project=$PROJECT" \
  --label "fnkcsh.repository=ssh://git@git.example.invalid/$USER_NAME/$PROJECT.git" --restart no \
  --platform linux/amd64 --label "fnkcsh.provenance=$MARK" --network "$NET" \
  --log-driver json-file --log-opt max-size=10m --log-opt max-file=3 \
  -e "SSH_PUBLIC_KEY=$(<"$work/id.pub")" -e "FNKC_PROJECT=$PROJECT" -e "FNKC_IMAGE_DIGEST=$IMAGE" \
  -e FNKC_IDLE_MINUTES=0 -e FNKC_CRAN_MIRROR=https://mirror.truenetwork.ru/CRAN/ \
  -e OMP_NUM_THREADS=1 -e OPENBLAS_NUM_THREADS=1 \
  -v "$C-project:$H/$PROJECT" -v "$C-data:$H/.positron-server/data" -v "$C-library:$H/.fnkc-library" \
  --memory 2g --memory-swap 2g --cpus 1 --pids-limit 512 --ulimit core=0 \
  --cap-drop ALL "${cap_args[@]}" --security-opt no-new-privileges \
  --init --entrypoint /usr/local/bin/fnkc-entrypoint -- "$IMAGE" >/dev/null
docker cp -- "$work/entrypoint" "$C:/usr/local/bin/fnkc-entrypoint"
docker start -- "$C" >/dev/null

step "wait for host keys and sshd"
ready=0
for _ in $(seq 60); do
  if docker exec -- "$C" sh -c 'test -s /etc/ssh/ssh_host_ed25519_key.pub && test -d /run/sshd && pgrep -x sshd' \
    >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 1
done
((ready)) || fail "container did not become ready"
hostkey="$(docker exec -- "$C" cat /etc/ssh/ssh_host_ed25519_key.pub)"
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
out="$(ssh "${SSH_OPTS[@]}" \
  -o "ProxyCommand=ssh ${SSH_OPTS[*]} -o ProxyCommand='$work/proxy $work/agent.json' -W 127.0.0.1:22 analyst@$PROJECT" \
  "analyst@$PROJECT" 'echo forwarded')" || fail "forwarding through the stream failed"
[[ "$out" == forwarded ]] || fail "unexpected forwarding output: $out"
echo "ok"

step "4. no published port"
ports="$(docker inspect -f '{{json .NetworkSettings.Ports}}' -- "$C")"
[[ "$(jq -c '[to_entries[] | select(.value != null)]' <<<"$ports")" == '[]' ]] || fail "published ports: $ports"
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
[[ "$err" == 'Error: project is not running' ]] || fail "stopped: $err"
echo "ok: $err"

step "all connect checks passed"
