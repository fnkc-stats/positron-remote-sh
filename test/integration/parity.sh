#!/usr/bin/env bash
# Integration (CI, the runner's Docker): parity of the bash server with positron-remote's wire contract, driven by the
# extension's own client. A disposable server container (Ubuntu) gets the bash server through server/install.sh, the
# runner's docker CLI and the runner's Docker socket, and its sshd; a node container runs
# test/integration/parity/driver.mts, which uses extension/src/client/transport.ts (SshTransport) unchanged over real
# SSH to the gateway account. The driver goes through ping, list, checkout, busy, stop, keep, start (twice), qualified
# stop, remove-check and remove, and checks each reply against its interface in extension/src/protocol.ts
# (docs/spec.md «Requests») and against positron-remote's outcome for that sequence.
#
# The project runs the Positron image as Open sends it: positronImage built on the pinned environment (the image of
# positron-remote's project template). The test builds that variant (the pinned environment plus the positron.* and
# r-env.base labels) and pushes it to a local registry, so the host pulls it by digest like a published one.
#
# Fixed names (containers fnkcsh-it-parity-*, user pty, registry port 5000): do not run this next to another copy of
# itself on one Docker host.
set -euo pipefail
shopt -s inherit_errexit

REPO="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
# The base of the test image (test/helpers/Dockerfile), as test/integration/install.sh
BASE=ubuntu:24.04@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b
# Node of extension/.nvmrc (type stripping, so the driver runs the extension's TypeScript without a build)
NODE=node:22.18.0-bookworm@sha256:3266bc9e8bee1acc8a77386eefaf574987d2729b8c5ec35b0dbd6ddbc40b0ce2
REGISTRY=registry:3@sha256:82f6ff4a7f982960c8aa51617fea3aabc485df6e55cce80d22deb1de36f1bc3c
# The environment image of positron-remote's project template (project-template/container.json @ 9ff6fca)
ENV_IMAGE=ghcr.io/fnkc-stats/r-env@sha256:13f9a16cc0fdae21e96a08d3fb7b1e937360de80991c0318ac7dda512514e24d
VARIANT_REPO=localhost:5000/r-env-positron
POSITRON_VERSION=2026.01.0-1
POSITRON_COMMIT=0123456789abcdef0123456789abcdef01234567
SRV=fnkcsh-it-parity-server
CLI=fnkcsh-it-parity-client
REG=fnkcsh-it-parity-registry
NET=fnkcsh-it-parity-net
USER_NAME=pty
PROJECT=paritydemo
P=/opt/fnkc-ctl-sh
ETC=/etc/fnkc-ctl-sh

work=''
# The user's project objects, found by their labels (the server names them)
remove_project_objects() {
  local kind ids
  ids="$(docker ps -aq --filter "label=fnkcsh.user=$USER_NAME" 2>/dev/null)" || ids=''
  [[ -z "$ids" ]] || xargs docker rm -f -- <<<"$ids" >/dev/null 2>&1 || true
  for kind in volume network; do
    ids="$(docker "$kind" ls -q --filter "label=fnkcsh.user=$USER_NAME" 2>/dev/null)" || ids=''
    [[ -z "$ids" ]] || xargs docker "$kind" rm -- <<<"$ids" >/dev/null 2>&1 || true
  done
}
cleanup() {
  docker rm -f -- "$CLI" "$SRV" "$REG" >/dev/null 2>&1 || true
  remove_project_objects
  docker network rm -- "$NET" >/dev/null 2>&1 || true
  [[ -z "$work" ]] || rm -rf -- "$work"
}
trap cleanup EXIT

step() { printf '\n==> %s\n' "$*"; }
fail() {
  printf 'FAIL: %s\n' "$*" >&2
  docker logs --tail 40 -- "fnkcsh-$USER_NAME-$PROJECT" >&2 2>&1 || true
  exit 1
}
# sx <command...>: run in the server container as root
sx() { docker exec -i -- "$SRV" "$@"; }

cleanup
work="$(mktemp -d)"

step "environment image and its Positron variant in a local registry"
docker pull --platform linux/amd64 -- "$ENV_IMAGE" >/dev/null
# Every fixture container has --memory: the capacity check counts a running container without a limit as the whole host.
docker run -d --name "$REG" --memory 128m -p 127.0.0.1:5000:5000 -- "$REGISTRY" >/dev/null
up=0
for _ in $(seq 30); do
  if curl -fsS -o /dev/null http://127.0.0.1:5000/v2/; then
    up=1
    break
  fi
  sleep 1
done
((up)) || fail "the local registry did not start"
printf 'FROM %s\n' "$ENV_IMAGE" | docker build -q --platform linux/amd64 \
  --label "positron.version=$POSITRON_VERSION" --label "positron.commit=$POSITRON_COMMIT" \
  --label "r-env.base=$ENV_IMAGE" -t "$VARIANT_REPO:parity" - >/dev/null
docker push -q -- "$VARIANT_REPO:parity" >/dev/null
variant="$(docker image inspect -f '{{json .RepoDigests}}' -- "$VARIANT_REPO:parity" |
  jq -r --arg r "$VARIANT_REPO@" 'map(select(startswith($r))) | first // ""')"
[[ "$variant" =~ ^localhost:5000/r-env-positron@sha256:[0-9a-f]{64}$ ]] || fail "variant digest: $variant"
# Only the pin remains, as on a host that pulled the published image
docker image rm -- "$VARIANT_REPO:parity" >/dev/null
docker pull -q -- "$variant" >/dev/null
echo "variant: $variant"

step "server container with the bash server"
docker network create -- "$NET" >/dev/null
docker run -d --name "$SRV" --memory 512m --hostname "$SRV" --network "$NET" -v /var/run/docker.sock:/var/run/docker.sock \
  -- "$BASE" sleep infinity >/dev/null
sx bash -c 'apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
  openssh-server jq util-linux tar coreutils passwd procps >/dev/null'
# The runner's docker CLI (same Ubuntu release), talking to the runner's daemon; group docker owns the socket.
# In /usr/bin: fnkc-ctl runs with PATH=/usr/sbin:/usr/bin:/sbin:/bin, as on a host with Docker from its packages.
docker cp -- "$(command -v docker)" "$SRV:/usr/bin/docker"
sock_gid="$(stat -c %g /var/run/docker.sock)"
[[ "$sock_gid" =~ ^[0-9]+$ ]] || fail "docker socket group: $sock_gid"
sx groupadd --system -g "$sock_gid" docker
# The server journal (logger) into a file the test prints on failure: the container has no syslog
sx tee /usr/bin/logger >/dev/null <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>/var/log/fnkc-journal.log
EOF
sx sh -c 'chmod 755 /usr/bin/logger && touch /var/log/fnkc-journal.log && chmod 666 /var/log/fnkc-journal.log'
# gh only answers whether it runs: this host does not require provenance (agent.json below).
sx sh -c 'printf "#!/bin/sh\nexit 0\n" >/usr/local/bin/gh && chmod 755 /usr/local/bin/gh'
sx mkdir -p /bundle
docker cp -- "$REPO/server" "$SRV:/bundle/server"
docker cp -- "$REPO/container" "$SRV:/bundle/container"
sx chown -R root:root /bundle
# install.sh validates its sshd drop-in with sshd -t, which needs host keys and the privilege separation directory
sx ssh-keygen -A >/dev/null
sx mkdir -p /run/sshd
sx /bundle/server/install.sh >/dev/null
jq -n --arg keys "$ETC/keys" --arg env "${ENV_IMAGE%@*}" --arg variant "$VARIANT_REPO" '{
  allowedImages: [$env, $variant], keysDir: $keys, limits: {memory: "2g", cpus: "1", pids: 512}, idleMinutes: 0,
  maxProjectsPerUser: 2, pullImages: false, requireProvenance: false, reserveMemory: "1g"
}' | sx sh -c "cat >$ETC/agent.json"
sx "$P/fnkc-ctl" admin check-config >/dev/null || fail "check-config"

step "user $USER_NAME and sshd"
ssh-keygen -q -t ed25519 -N '' -C "$USER_NAME@ci" -f "$work/id"
docker cp -- "$work/id.pub" "$SRV:/tmp/$USER_NAME.pub"
sx "$P/fnkc-ctl" admin add-user "$USER_NAME" "/tmp/$USER_NAME.pub" >/dev/null
sx /usr/sbin/sshd
hostkey="$(sx cat /etc/ssh/ssh_host_ed25519_key.pub)"
[[ "$hostkey" =~ ^(ssh-ed25519\ [A-Za-z0-9+/]+=*)( .*)?$ ]] || fail "unexpected host key: $hostkey"
printf '%s %s\n' "$SRV" "${BASH_REMATCH[1]}" >"$work/known_hosts"

step "client container: the extension's sources and the driver"
docker run -d --name "$CLI" --memory 512m --network "$NET" -- "$NODE" sleep infinity >/dev/null
docker exec -- "$CLI" mkdir -p /work /root/.ssh
tar -C "$REPO" -cf - -- extension/package.json extension/src test/integration/parity |
  docker exec -i -- "$CLI" tar -C /work -xf -
docker cp -- "$work/id" "$CLI:/root/.ssh/id_ed25519"
docker cp -- "$work/known_hosts" "$CLI:/root/.ssh/known_hosts"
docker exec -- "$CLI" sh -c 'chown -R root:root /root/.ssh && chmod 700 /root/.ssh && chmod 600 /root/.ssh/*'

step "parity: the extension's SshTransport against the bash server"
t0="$(date +%s)"
if ! docker exec \
  -e "PARITY_SSH=fnkcsh@$SRV" -e PARITY_SSH_KEY=/root/.ssh/id_ed25519 -e "PARITY_USER=$USER_NAME" \
  -e "PARITY_PROJECT=$PROJECT" -e "PARITY_REPOSITORY=ssh://git@git.example.invalid/$USER_NAME/$PROJECT.git" \
  -e "PARITY_OTHER_REPOSITORY=ssh://git@git.example.invalid/someone/$PROJECT.git" \
  -e "PARITY_IMAGE=$ENV_IMAGE" -e "PARITY_VARIANT=$variant" -e PARITY_REVISION=1111111111111111111111111111111111111111 \
  -e "PARITY_POSITRON_VERSION=$POSITRON_VERSION" -e "PARITY_POSITRON_COMMIT=$POSITRON_COMMIT" \
  -- "$CLI" node --disable-warning=ExperimentalWarning /work/test/integration/parity/driver.mts; then
  # The transport keeps only the reply: show the server's stderr for a plain list and the user's containers
  echo '--- list over plain ssh, with the server stderr'
  docker exec -- "$CLI" ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -- "fnkcsh@$SRV" fnkc-ctl agent list || true
  docker ps -a --filter "label=fnkcsh.user=$USER_NAME" || true
  echo '--- docker, the networks of the user and network events since the driver started'
  docker version --format 'client {{.Client.Version}} server {{.Server.Version}}' || true
  docker network ls --filter "label=fnkcsh.user=$USER_NAME" || true
  docker events --since "$t0" --until "$(date +%s)" --filter type=network || true
  echo '--- server journal'
  sx tail -n 60 /var/log/fnkc-journal.log || true
  fail "the driver reported mismatches (above)"
fi

step "no objects of $USER_NAME left after remove"
left="$(docker ps -aq --filter "label=fnkcsh.user=$USER_NAME")$(docker volume ls -q --filter "label=fnkcsh.user=$USER_NAME")"
[[ -z "$left" ]] || fail "left after remove: $left"

printf '\nOK: parity of ping, list, checkout, busy, keep, start, stop, remove-check, remove\n'
