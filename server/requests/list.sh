#!/usr/bin/env bash
# list: the user's project containers (docs/spec.md «Requests»; src/agent.ts list, idleState). ContainerInfo[], one
# object per project container, optional fields left out:
#
#   {"memory": "1.4GiB / 8GiB", "project": "...", "repository": "...", "container": "fnkcsh-<user>-<project>",
#    "running": true, "state": "running", "image": "<pinned image>", "sshPort": n,
#    "busy": false, "noWindowSince": "<ISO>", "stopsAt": "<ISO>", "notice": true}
#
# Only containers that pass the ownership check (find_owned: labels and name) and are named as a project container
# (isProjectContainer: not the recovery container) are listed, so other users' and spoofed containers never show.
#
# memory: `docker stats` of the listed running containers, at most 15 s; a failure only leaves the field out (a
# warning). image: the pin the container was created from (FNKC_IMAGE_DIGEST), else its Config.Image.
# Idle fields: only where the idle watch runs (idleMinutes > 0), from /run/fnkc-idle of each running container
# (container/idle-watch.sh), at most 10 s each; a failed read leaves them out.
#
# The container is the user's own, so what it prints is untrusted: the idle file is read at most 4 KiB, only
# "<key>=<1 to 9 digits>" lines count, and jq writes every value. Read-only, no lock (as positron-remote).
source "$FNKC_LIB/request.sh"
source "$FNKC_LIB/config.sh"
config_file=''
[[ ! -e "$FNKC_AGENT_CONFIG" ]] || config_file="$FNKC_AGENT_CONFIG"
config_require "$config_file"
source "$FNKC_LIB/docker.sh"

# Cap on what is read of /run/fnkc-idle (a few short lines when the idle watch writes it).
IDLE_FILE_BYTES=4096

owned="$(find_owned container "$FNKC_USER")"
projects="$(jq -c --arg prefix "$FNKC_PREFIX-$FNKC_USER-" --arg p "$LABEL_PROJECT" \
  'map(select((.Name | ltrimstr("/")) == $prefix + .Config.Labels[$p]))' <<<"$owned")"

# Names passed is_owned, so each is a valid container name on one line.
names="$(jq -r '.[] | select(.State.Running == true) | .Name | ltrimstr("/")' <<<"$projects")"
running=()
[[ -z "$names" ]] || mapfile -t running <<<"$names"

stats=''
if ((${#running[@]})); then
  # Memory figures are a convenience: a busy host whose stats are slow still gets its list.
  docker_capture -t 15 -- stats --no-stream --format $'{{.Name}}\t{{.MemUsage}}' -- "${running[@]}"
  stats="$DOCKER_OUT"
  ((DOCKER_STATUS == 0)) || warn "memory use not shown: $(_docker_why)"
fi

# What the idle watch last wrote, by container name (only where it runs: idleMinutes on this host).
idle='{}'
if ((CFG_IDLE_MINUTES > 0)); then
  for name in "${running[@]}"; do
    docker_capture -t 10 -- exec -- "$name" head -c "$IDLE_FILE_BYTES" -- /run/fnkc-idle
    ((DOCKER_STATUS == 0)) || continue
    idle="$(jq -c --arg n "$name" --arg t "$DOCKER_OUT" '. + {($n): $t}' <<<"$idle")"
  done
fi

now_ms="$(date -u +%s%3N)"
is_uint "$now_ms" || die "list: cannot read the clock"

jq -c --argjson idle "$idle" --arg stats "$stats" --argjson now "$now_ms" \
  --argjson interval "${CFG_IDLE_CHECK_SECONDS:-60}" --arg lp "$LABEL_PROJECT" --arg lr "$LABEL_REPOSITORY" '
  # Milliseconds since the epoch as Date.toISOString; null outside years 1970 to 9999 (the field is left out).
  def iso($ms):
    if $ms < 0 or $ms > 253402300799999 then null
    else ($ms / 1000 | floor) as $s
      | ($s | strftime("%Y-%m-%dT%H:%M:%S")) + "." + ($ms - $s * 1000 + 1000 | tostring | .[1:]) + "Z"
    end;
  # idleState: /run/fnkc-idle as ContainerInfo fields; one check is $interval seconds.
  def idle_state($text):
    ($text | split("\n") | map(split("=") | select(length == 2 and (.[1] | test("\\A[0-9]{1,9}\\z"))))
      | map({(.[0]): (.[1] | tonumber)}) | add // {}) as $v
    | if ($v | has("no_window")) | not then {}
      else {busy: ($v.busy == 1)}
        | if $v.no_window > 0 and ($v | has("stop_in")) then
            .noWindowSince = iso($now - $v.no_window * $interval * 1000)
            # Quiet: the idle rule comes first
            | (($v.idle_limit // 0) - ($v.idle // 0)) as $idle_left
            | .stopsAt = iso($now + ([0, (if .busy then $v.stop_in else ([$v.stop_in, $idle_left] | min) end)]
                | max) * $interval * 1000)
          else . end
        | if $v.notice == 1 then .notice = true else . end
      end;
  ($stats | split("\n") | map(split("\t") | select(length >= 2 and .[0] != "" and .[1] != ""
      and (.[1] | length <= 64 and (test("[[:cntrl:]]") | not))))
    | map({(.[0]): .[1]}) | add // {}) as $memory
  | map((.Name | ltrimstr("/")) as $n
    | (.Config.Labels // {}) as $l
    | {memory: $memory[$n], project: ($l[$lp] // ""), repository: (($l[$lr] | strings) // null),
        container: $n, running: (.State.Running == true), state: ((.State.Status | strings) // ""),
        image: (((.Config.Env // []) | map(strings | select(startswith("FNKC_IMAGE_DIGEST="))) | first
            | ltrimstr("FNKC_IMAGE_DIGEST=")) // (.Config.Image | strings) // ""),
        sshPort: (((.NetworkSettings.Ports // {})["22/tcp"] // [] | .[0].HostPort // null | strings
            | select(test("\\A[0-9]{1,5}\\z")) | tonumber) // null)}
      + (if $idle | has($n) then idle_state($idle[$n]) else {} end)
    | with_entries(select(.value != null)))' <<<"$projects"
